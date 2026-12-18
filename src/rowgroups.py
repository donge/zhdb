"""Streaming Arrow importer. The Zig reader only needs libzstd."""
import os
import struct
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor

import pyarrow as pa
import pyarrow.compute as pc
import pyarrow.csv as csv
import pyarrow.parquet as pq


def kind(t):
    if pa.types.is_integer(t) or pa.types.is_boolean(t) or pa.types.is_timestamp(t):
        return 0
    if pa.types.is_floating(t):
        return 1
    if (pa.types.is_string(t) or pa.types.is_binary(t) or pa.types.is_date(t)
            or pa.types.is_large_string(t) or pa.types.is_large_binary(t)):
        return 2
    raise TypeError(f"unsupported field type {t}")


def values(a):
    size = a.type.byte_width
    return memoryview(a.buffers()[1])[a.offset * size:(a.offset + len(a)) * size]


def merge_batches(pending):
    if len(pending) == 1:
        return pending[0]
    return pa.Table.from_batches(pending).combine_chunks().to_batches()[0]


def grouped(batches):
    target = int(os.getenv("ZHDB_RG_ROWS", "131072"))
    pending = []
    n = 0
    for b in batches:
        if not b.num_rows:
            continue
        pending.append(b)
        n += b.num_rows
        if n >= target:
            yield merge_batches(pending)
            pending = []
            n = 0
    if pending:
        yield merge_batches(pending)


def encode(a):
    dictionary = None
    k = kind(a.type)
    lo = hi = 0
    mask = b""
    if a.null_count:
        mask = pc.is_valid(a).buffers()[1].to_pybytes()[:(len(a) + 7) // 8]
    if k == 2:
        if pa.types.is_date(a.type):
            a = a.cast(pa.string())
        d = pc.dictionary_encode(pc.fill_null(a.cast(pa.binary()), b""))
        dictionary = d.dictionary if not mask else None
        offsets, data = d.dictionary.buffers()[1:]
        width = 1 if len(d.dictionary) <= 256 else 2 if len(d.dictionary) <= 65536 else 4
        ids = d.indices.cast({1: pa.uint8(), 2: pa.uint16(), 4: pa.uint32()}[width])
        prefix = b"".join((mask, struct.pack("<I", len(d.dictionary)), offsets))
        codes = values(ids)
        if len(data) >= 256 * 1024:
            # String blocks have no numeric bounds. Store raw/compressed
            # prefix sizes in lo and compressed code size in hi.
            # A Zstd skippable frame indexes the independently compressed
            # text pages. Older readers still see the same uncompressed bytes.
            page_size = 1024 * 1024
            pages = [pa.compress(data.slice(i, min(page_size, len(data) - i)), codec="zstd")
                     for i in range(0, len(data), page_size)]
            index = struct.pack(f"<II{len(pages)}I", 0x184D2A51, 4 * len(pages), *map(len, pages))
            frames = [pa.compress(prefix, codec="zstd"), index, *pages, pa.compress(codes, codec="zstd")]
            lo = (len(prefix) << 32) | len(frames[0])
            hi = len(frames[-1])
            size = len(prefix) + len(data) + len(codes)
            return struct.pack("<BBIIqq", width, bool(mask), size, sum(map(len, frames)), lo, hi), frames, dictionary
        raw = b"".join((prefix, data, codes))
    else:
        if pa.types.is_timestamp(a.type):
            a = a.cast(pa.timestamp("s"))
        a = a.cast(pa.float64() if k else pa.int64())
        if a.null_count:
            a = pc.fill_null(a, 0)
        if k == 0:
            bounds = pc.min_max(a).as_py()
            lo, hi = bounds["min"], bounds["max"]
            for bits in (8, 16, 32):
                limit = 1 << (bits - 1)
                if -limit <= lo and hi < limit:
                    a = a.cast(getattr(pa, f"int{bits}")())
                    break
        width = a.type.byte_width
        payload = values(a)
        raw = b"".join((mask, payload)) if mask else payload
    compressed = pa.compress(raw, codec="zstd")
    return struct.pack("<BBIIqq", width, bool(mask), len(raw), len(compressed), lo, hi), [compressed], dictionary


def global_ids(parts):
    # Only keep dictionaries with substantial cross-group reuse. Arrow
    # resolves collisions by value and assigns dense, first-seen IDs.
    if len(parts) < 4:
        return
    local = pa.chunked_array(parts)
    if len(local) < 256:
        return
    encoded = pc.dictionary_encode(local)
    unique = encoded.chunk(0).dictionary
    if len(unique) * 2 > len(local):
        return
    starts = [0]
    for part in parts:
        starts.append(starts[-1] + len(part))
    offsets, text = unique.buffers()[1:]
    raw = b"".join([struct.pack("<I", len(unique)), offsets, text,
                    struct.pack(f"<{len(starts)}I", *starts),
                    *(values(chunk.indices) for chunk in encoded.chunks)])
    return len(raw), pa.compress(raw, codec="zstd")


def load(src, dst, schema):
    jobs = int(os.getenv("ZHDB_STREAM_JOBS", "8"))
    if not 1 <= jobs <= 64 or sys.byteorder != "little":
        raise ValueError("requires 1–64 workers and little-endian input buffers")
    pa.set_cpu_count(jobs)
    if schema:
        with open(schema) as f:
            header = f.readline().strip()
        if not header.startswith("#schema:"):
            raise ValueError("missing #schema:")
        types = {"int": pa.int64(), "float": pa.float64(), "text": pa.binary(),
                 "date": pa.string(), "timestamp": pa.timestamp("s")}
        fields = [item.strip().split(":") for item in header[8:].split("\t")]
        names = [name for name, _ in fields]
        reader = csv.open_csv(src, csv.ReadOptions(column_names=names, block_size=int(os.environ.get("ZHDB_RG_CSV_BLOCK", str(8 << 20)))),
            csv.ParseOptions(delimiter=",", ignore_empty_lines=False) if src.endswith(".csv")
            else csv.ParseOptions(delimiter="\t", quote_char=False, ignore_empty_lines=False),
            csv.ConvertOptions(column_types={n: types[t] for n, t in fields},
                               null_values=["\\N", "NULL"], strings_can_be_null=True))
        columns, batches = reader.schema, reader
    else:
        reader = pq.ParquetFile(src, pre_buffer=False)
        columns = reader.schema_arrow
        date_columns = {name.strip().lower() for name in os.getenv("ZHDB_PARQUET_DATE_COLUMNS", "").split(",") if name.strip()}
        date_indices = []
        fields = list(columns)
        for i, field in enumerate(columns):
            if field.name.lower() in date_columns and pa.types.is_integer(field.type):
                fields[i] = pa.field(field.name, pa.string(), nullable=field.nullable, metadata=field.metadata)
                date_indices.append(i)
        if date_indices:
            columns = pa.schema(fields, metadata=columns.metadata)
            raw_batches = reader.iter_batches(batch_size=int(os.environ.get("ZHDB_RG_ROWS", "131072")))
            def make_batches():
                for batch in raw_batches:
                    cols = list(batch.columns)
                    for idx in date_indices:
                        cols[idx] = cols[idx].cast(pa.int32()).cast(pa.date32()).cast(pa.string())
                    yield pa.RecordBatch.from_arrays(cols, schema=columns)
            batches = make_batches()
        else:
            batches = reader.iter_batches(batch_size=int(os.environ.get("ZHDB_RG_ROWS", "131072")))
    if not 0 < len(columns) <= 4096 or len(set(n.lower() for n in columns.names)) != len(columns):
        raise ValueError("invalid columns")
    with tempfile.NamedTemporaryFile(dir=os.path.dirname(dst) or ".", delete=False) as f:
        try:
            f.write(struct.pack("<4sQH", b"ZRG2", 0, len(columns)))
            for field in columns:
                name = field.name.encode()
                if not name or b"\0" in name:
                    raise ValueError("invalid column name")
                f.write(struct.pack("<BH", kind(field.type), len(name)) + name)
            rows = 0
            index = bytearray()
            # Bound retained input independently of the number of rows.
            budget = int(os.getenv("ZHDB_RG_DICT_MB", "512")) << 20
            candidates = {i: [] for i, field in enumerate(columns) if kind(field.type) == 2 and budget > 0}
            # Keep one moderately repetitive column per width.
            ints = {}
            int_budget = int(os.getenv("ZHDB_RG_INT_MB", "1536")) << 20
            sizes = [0] * len(columns)
            with ThreadPoolExecutor(jobs) as pool:
                for batch in grouped(batches):
                    if not batch.num_rows:
                        continue
                    chunks = list(pool.map(encode, batch.columns))
                    if not rows and batch.num_rows >= 4096 and int_budget > 0 and budget > 0:
                        best = {}
                        for ci, (header, _, _) in enumerate(chunks):
                            if kind(columns[ci].type) or header[0] < 4 or header[1]:
                                continue
                            sample = batch.column(ci)
                            if not pa.types.is_integer(sample.type):
                                continue
                            ratio = pc.count_distinct(sample).as_py() / batch.num_rows
                            if .015 <= ratio <= .12:
                                best[header[0]] = max(best.get(header[0], (0, 0)), (ratio, -ci))
                        ints = {-ci: [] for _, ci in best.values()}
                    for ci in list(ints):
                        header = chunks[ci][0]
                        nbytes = batch.num_rows * (ints[ci][0].type.byte_width if ints[ci] else header[0])
                        if header[1] or nbytes > int_budget or (ints[ci] and header[0] > ints[ci][0].type.byte_width):
                            int_budget += sum(x.nbytes for x in ints.pop(ci))
                            continue
                        t = ints[ci][0].type if ints[ci] else getattr(pa, f"int{header[0]*8}")()
                        part = batch.column(ci).cast(t)
                        ints[ci].append(part)
                        int_budget -= part.nbytes
                    index.extend(struct.pack("<I", batch.num_rows))
                    for ci, (header, _, part) in enumerate(chunks):
                        index.extend(header)
                        if ci not in candidates:
                            continue
                        if (part is None or part.nbytes > budget or
                                sizes[ci] + part.nbytes > 128 << 20 or
                                len(part) * 2 > batch.num_rows and batch.num_rows >= 4096):
                            del candidates[ci]
                            budget += sizes[ci]
                            continue
                        candidates[ci].append(part)
                        sizes[ci] += part.nbytes
                        budget -= part.nbytes
                    for _, frames, _ in chunks:
                        f.writelines(frames)
                    rows += batch.num_rows
                    del chunks
            allowance = f.tell() // 50
            extended = False
            for ci, parts in candidates.items():
                result = global_ids(parts)
                if not result:
                    continue
                raw, blob = result
                if len(blob) + 10 > allowance:
                    continue
                index.extend(struct.pack("<HII", ci, raw, len(blob)))
                f.write(blob)
                allowance -= len(blob) + 10
                extended = True
            allowance += f.tell() // 50
            numeric = False
            # Store IDs, never counts or query outputs. Original value blocks
            # remain independently readable by scans that don't need IDs.
            for ci in sorted(ints, key=lambda i: -ints[i][0].type.byte_width):
                parts = ints[ci]
                if len(parts) < 4 or 4 * rows > 1 << 30:
                    continue
                enc = pc.dictionary_encode(pa.chunked_array(parts))
                ndv = len(enc.chunk(0).dictionary)
                if not ndv or ndv > rows // 4:
                    continue
                packed = [pa.compress(values(c.indices), codec="zstd") for c in enc.chunks]
                size = 4 + 4 * len(parts) + sum(map(len, packed))
                if size + 10 > allowance or list(map(len, enc.chunks)) != list(map(len, parts)):
                    continue
                index.extend(struct.pack("<HII", ci, 4 * rows, size))
                f.write(struct.pack(f"<{1+len(parts)}I", ndv, *map(len, packed)))
                f.writelines(packed)
                numeric = True
                allowance -= size + 10
            f.write(index)
            f.write(struct.pack("<Q", len(index)))
            if extended or numeric:
                f.seek(0)
                f.write(b"ZRG4" if numeric else b"ZRG3")
            f.seek(4)
            f.write(struct.pack("<Q", rows))
            f.flush()
            os.fsync(f.fileno())
            f.close()
            os.replace(f.name, dst)
        except BaseException:
            os.unlink(f.name)
            raise
    print(f"{rows} rows, {len(columns)} columns, {os.path.getsize(dst)} bytes")


if __name__ == "__main__":
    load(*sys.argv[1:])
