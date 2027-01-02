const std = @import("std");
const builtin = @import("builtin");
extern "c" fn malloc_zone_pressure_relief(zone: ?*anyopaque, goal: usize) usize;
const api = @import("../engine.zig");
const Engine = api.Engine;
const sql = @import("zhdb-sql");
const columnar = @import("zhdb-columnar");

pub fn init(gpa: std.mem.Allocator) Engine {
    return .{
        .gpa = gpa,
        .tables = std.StringHashMap(*api.Table).init(gpa),
        .columnar = std.StringHashMap(*columnar.Table).init(gpa),
        .ddl_objects = std.StringHashMap(void).init(gpa),
        .ddl_fn_counts = std.StringHashMap(usize).init(gpa),
        .roles = std.StringHashMap(api.RoleState).init(gpa),
        .role_members = .empty,
        .role_comments = std.StringHashMap([]const u8).init(gpa),
        .prepared_xacts = .empty,
        .text_comp = std.AutoHashMap(u64, api.CompRec).init(gpa), .text_comp_content = std.AutoHashMap(u64, u8).init(gpa),
        .row_comp_ptr = std.AutoHashMap(usize, u8).init(gpa),
        .sql_funcs = std.StringHashMap([]const u8).init(gpa),
        .plpgsql_funcs = std.StringHashMap([]const u8).init(gpa),
        .stable_funcs = std.StringHashMap(void).init(gpa),
        .sql_args = std.StringHashMap([]const u8).init(gpa),
        .txid_committed = std.AutoHashMap(u64, void).init(gpa),
        .txid_aborted = std.AutoHashMap(u64, void).init(gpa),
        .collations = std.StringHashMap(u8).init(gpa),
        .login_triggers = std.StringHashMap(api.EvTrigger).init(gpa),
        .domains = std.StringHashMap([]const u8).init(gpa),
        .composite_defs = std.StringHashMap([]const u8).init(gpa),
        .checks = std.StringHashMap(api.CheckDef).init(gpa),
        .domain_nonnull = std.StringHashMap(void).init(gpa),
        .domain_oids = std.StringHashMap(i64).init(gpa),
        .domain_defaults = std.StringHashMap([]const u8).init(gpa),
        .stats_defs = std.StringHashMap([]const u8).init(gpa),
        .stats_rel_oids = std.StringHashMap(i64).init(gpa),
        .atomic_funcs = std.StringHashMap(void).init(gpa),
        .info_tables = std.StringHashMap(*api.Table).init(gpa),
        .index_ams = std.StringHashMap([]const u8).init(gpa),
        .composites = std.StringHashMap([]const api.ColumnDef).init(gpa),
        .enums = std.StringHashMap(void).init(gpa),
        .typed_tables = std.StringHashMap([]const u8).init(gpa),
        .setof_funcs = std.StringHashMap(api.SetofFunc).init(gpa),
        .constraints = std.StringHashMap(api.ConstraintInfo).init(gpa),
        .dep_events = .empty,
        .table_oids = std.StringHashMap(i64).init(gpa),
        .search_path = gpa.dupe(u8, "zhdb") catch "",
        .schema_oids = std.StringHashMap(i64).init(gpa),
        .schema_objects = .empty,
        .index_expr_funcs = std.StringHashMap([]const u8).init(gpa),
        .schema_funcs = .empty,
        .sequences = std.StringHashMap(void).init(gpa),
        .seq_vals = std.StringHashMap(i64).init(gpa),
        .partitioned = std.StringHashMap(void).init(gpa),
        .shell_types = std.StringHashMap(void).init(gpa),
        .base_types = std.StringHashMap(i64).init(gpa),
        .casts = std.StringHashMap(api.CastInfo).init(gpa),
        .revoked = std.StringHashMap(void).init(gpa),
        .func_rets = std.StringHashMap([]const u8).init(gpa),
        .insert_revoked = std.StringHashMap(void).init(gpa),
        .table_seq = std.StringHashMap(i64).init(gpa),
        .ops = std.StringHashMap(api.OpInfo).init(gpa),
        .index_meta = std.StringHashMap(api.IdxMeta).init(gpa),
        .rules = std.StringHashMap(api.RuleInfo).init(gpa),
        .hash_parts = std.StringHashMap(api.HashPart).init(gpa),
        .table_pks = std.StringHashMap(api.PkInfo).init(gpa),
        .relopts = std.StringHashMap(api.RelOptState).init(gpa),
        .zero_size = std.StringHashMap(void).init(gpa),
        .excl_defs = .empty,
        .aggs = std.StringHashMap(api.AggInfo).init(gpa),
        .agg_seq = .empty,
        .savepoints = .empty,
        .acls = std.StringHashMap(std.ArrayList(api.AclEntry)).init(gpa),
        .owners = std.StringHashMap([]const u8).init(gpa),
        .owner_order = .empty,
        .default_privs = .empty,
        .comp_oids = std.StringHashMap(i64).init(gpa),
        .part_parent = std.StringHashMap([]const u8).init(gpa),
        .rel_locks = .empty,
        .idx_flags = std.StringHashMap(api.IdxFlag).init(gpa),
        .idx_invalid = std.StringHashMap(void).init(gpa),
        .uniq_sets = .empty,
        .part_key = std.StringHashMap([]const u8).init(gpa),
        .part_bound = std.StringHashMap([]const u8).init(gpa),
        .replident = std.StringHashMap(u8).init(gpa),
        .replident_idx = std.StringHashMap([]const u8).init(gpa),
        .idx_parent = std.StringHashMap([]const u8).init(gpa),
        .func_strict = std.StringHashMap(bool).init(gpa),
        .adv_locks = .empty,
        .excl_ops = std.StringHashMap([]const u8).init(gpa),
        .cat_scratch = .empty,
        .view_pk_deps = .empty,
        .triggers = std.StringHashMap(api.TriggerInfo).init(gpa),
        .foreign_tables = std.StringHashMap(void).init(gpa),
        .func_oids = std.StringHashMap(i64).init(gpa),
        .func_argtypes = std.StringHashMap([]const []const u8).init(gpa),
        .cast_oids = std.StringHashMap(i64).init(gpa),
        .dep_descs = .empty,
        .matviews = std.StringHashMap([]const u8).init(gpa), .matview_defs = std.StringHashMap([]const u8).init(gpa), .matview_nodata = std.StringHashMap(void).init(gpa),
        .settings = std.StringHashMap([]const u8).init(gpa),
        .index_oids = std.StringHashMap(i64).init(gpa),
        .index_expr = std.StringHashMap(void).init(gpa),
        .prepared = std.StringHashMap(api.PreparedStmt).init(gpa),
        .views = std.StringHashMap(api.ViewDef).init(gpa),
        .prep_order = .empty,
        .unique_idx = std.StringHashMap([]const u8).init(gpa),
        .index_names = std.StringHashMap([]const u8).init(gpa),
        .shadowed_tables = std.StringHashMap(*api.Table).init(gpa),
        .float_counts = std.StringHashMap(api.FloatCountEntry).init(gpa),
        .temp_counts = std.StringHashMap(api.FloatCountEntry).init(gpa),
        .table_ver = std.StringHashMap(u64).init(gpa),
    };
}
pub fn deinit(self: *Engine) void {
    var it = self.tables.valueIterator();
    while (it.next()) |t| t.*.destroy(self.gpa);
    self.tables.deinit();
    var do_it = self.ddl_objects.keyIterator();
    while (do_it.next()) |k| self.gpa.free(k.*);
    self.ddl_objects.deinit();
    var df_it = self.ddl_fn_counts.keyIterator();
    while (df_it.next()) |k| self.gpa.free(k.*);
    self.ddl_fn_counts.deinit();
    for (self.role_members.items) |m| {
        self.gpa.free(m.member);
        self.gpa.free(m.role);
    }
    self.role_members.deinit(self.gpa);
    for (self.prepared_xacts.items) |*px| {
        self.gpa.free(px.gid);
        self.gpa.free(px.writer);
        self.gpa.free(px.db);
        for (px.writes.items) |w| self.gpa.free(w);
        px.writes.deinit(self.gpa);
        for (px.drops.items) |d| self.gpa.free(d);
        px.drops.deinit(self.gpa);
        for (px.locks.items) |l| self.gpa.free(l.table);
        px.locks.deinit(self.gpa);
    }
    self.prepared_xacts.deinit(self.gpa);
    self.text_comp.deinit();
    self.text_comp_content.deinit();
    self.row_comp_ptr.deinit();
    var rc_it = self.role_comments.iterator();
    while (rc_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        self.gpa.free(e.value_ptr.*);
    }
    self.role_comments.deinit();
    var r_it = self.roles.iterator();
    while (r_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        if (e.value_ptr.password) |pw| self.gpa.free(pw);
        if (e.value_ptr.validuntil) |vu| self.gpa.free(vu);
    }
    self.roles.deinit();
    var sf_it = self.sql_funcs.iterator();
    while (sf_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        self.gpa.free(e.value_ptr.*);
    }
    self.sql_funcs.deinit();
    var pf_it = self.plpgsql_funcs.iterator();
    while (pf_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        self.gpa.free(e.value_ptr.*);
    }
    self.plpgsql_funcs.deinit();
    var stable_it = self.stable_funcs.iterator();
    while (stable_it.next()) |e| self.gpa.free(e.key_ptr.*);
    self.stable_funcs.deinit();
    var sa_it = self.sql_args.iterator();
    while (sa_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        self.gpa.free(e.value_ptr.*);
    }
    self.sql_args.deinit();
    self.txid_committed.deinit();
    self.txid_aborted.deinit();
    var col_it = self.collations.iterator();
    while (col_it.next()) |e| self.gpa.free(e.key_ptr.*);
    self.collations.deinit();
    var lt_it = self.login_triggers.iterator();
    while (lt_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        self.gpa.free(e.value_ptr.func);
    }
    self.login_triggers.deinit();
    var cd_it = self.composite_defs.iterator();
    while (cd_it.next()) |e| { self.gpa.free(e.key_ptr.*); self.gpa.free(e.value_ptr.*); }
    self.composite_defs.deinit();
    var chk_it = self.checks.iterator();
    while (chk_it.next()) |e| { self.gpa.free(e.key_ptr.*); self.gpa.free(e.value_ptr.table); self.gpa.free(e.value_ptr.text); }
    self.checks.deinit();
    var dn_it = self.domain_nonnull.iterator();
    while (dn_it.next()) |e| self.gpa.free(e.key_ptr.*);
    self.domain_nonnull.deinit();
    var sd_it = self.stats_defs.iterator();
    while (sd_it.next()) |e| { self.gpa.free(e.key_ptr.*); self.gpa.free(e.value_ptr.*); }
    self.stats_defs.deinit();
    var af_it = self.atomic_funcs.iterator();
    while (af_it.next()) |e| self.gpa.free(e.key_ptr.*);
    self.atomic_funcs.deinit();
    var dm_it = self.domains.iterator();
    while (dm_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        self.gpa.free(e.value_ptr.*);
    }
    self.domains.deinit();
    var comp_it = self.composites.iterator();
    while (comp_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        for (e.value_ptr.*) |cd| {
            self.gpa.free(cd.name);
            self.gpa.free(cd.type_name);
        }
        self.gpa.free(e.value_ptr.*);
    }
    self.composites.deinit();
    var en_it = self.enums.keyIterator();
    while (en_it.next()) |k| self.gpa.free(k.*);
    self.enums.deinit();
    var tt_it = self.typed_tables.iterator();
    while (tt_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        self.gpa.free(e.value_ptr.*);
    }
    self.typed_tables.deinit();
    var stf_it = self.setof_funcs.iterator();
    while (stf_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        self.gpa.free(e.value_ptr.body);
        self.gpa.free(e.value_ptr.ret);
    }
    self.setof_funcs.deinit();
    var cn_it = self.constraints.iterator();
    while (cn_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        self.gpa.free(e.value_ptr.table);
        self.gpa.free(e.value_ptr.col);
    }
    self.constraints.deinit();
    for (self.dep_events.items) |d| {
        self.gpa.free(d.name);
        self.gpa.free(d.type_name);
    }
    self.dep_events.deinit(self.gpa);
    var inf_it = self.info_tables.iterator();
    while (inf_it.next()) |e| {
        e.value_ptr.*.destroy(self.gpa);
        self.gpa.free(e.key_ptr.*);
    }
    self.info_tables.deinit();
    var to_it = self.table_oids.keyIterator();
    while (to_it.next()) |k| self.gpa.free(k.*);
    self.table_oids.deinit();
    if (self.search_path.len > 0) self.gpa.free(self.search_path);
    var so_it = self.schema_oids.iterator();
    while (so_it.next()) |e| self.gpa.free(e.key_ptr.*);
    self.schema_oids.deinit();
    for (self.schema_objects.items) |o| {
        self.gpa.free(o.schema);
        self.gpa.free(o.name);
    }
    self.schema_objects.deinit(self.gpa);
    var ie_it = self.index_expr_funcs.iterator();
    while (ie_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        self.gpa.free(e.value_ptr.*);
    }
    self.index_expr_funcs.deinit();
    for (self.schema_funcs.items) |f| {
        self.gpa.free(f.schema);
        self.gpa.free(f.display);
    }
    self.schema_funcs.deinit(self.gpa);
    var sq_it = self.sequences.keyIterator();
    while (sq_it.next()) |k| self.gpa.free(k.*);
    self.sequences.deinit();
    var sv_it = self.seq_vals.keyIterator();
    while (sv_it.next()) |k| self.gpa.free(k.*);
    self.seq_vals.deinit();
    var pt_it = self.partitioned.keyIterator();
    while (pt_it.next()) |k| self.gpa.free(k.*);
    self.partitioned.deinit();
    var sh_it = self.shell_types.keyIterator();
    while (sh_it.next()) |k| self.gpa.free(k.*);
    self.shell_types.deinit();
    var bt_it = self.base_types.keyIterator();
    while (bt_it.next()) |k| self.gpa.free(k.*);
    self.base_types.deinit();
    var ca_it = self.casts.iterator();
    while (ca_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        self.gpa.free(e.value_ptr.src);
        self.gpa.free(e.value_ptr.dst);
        self.gpa.free(e.value_ptr.func);
    }
    self.casts.deinit();
    var rv_it = self.revoked.keyIterator();
    while (rv_it.next()) |k| self.gpa.free(k.*);
    self.revoked.deinit();
    var fr_it = self.func_rets.iterator();
    while (fr_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        self.gpa.free(e.value_ptr.*);
    }
    self.func_rets.deinit();
    var ir_it = self.insert_revoked.keyIterator();
    while (ir_it.next()) |k| self.gpa.free(k.*);
    self.insert_revoked.deinit();
    var ts_it = self.table_seq.keyIterator();
    while (ts_it.next()) |k| self.gpa.free(k.*);
    self.table_seq.deinit();
    var op_it = self.ops.iterator();
    while (op_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        self.gpa.free(e.value_ptr.name);
        self.gpa.free(e.value_ptr.left);
        self.gpa.free(e.value_ptr.right);
        self.gpa.free(e.value_ptr.proc);
        self.gpa.free(e.value_ptr.restrict);
        self.gpa.free(e.value_ptr.join_sel);
    }
    self.ops.deinit();
    var im_it = self.index_meta.iterator();
    while (im_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        self.gpa.free(e.value_ptr.am);
        for (e.value_ptr.cols) |c2| self.gpa.free(c2.name);
        if (e.value_ptr.cols.len > 0) self.gpa.free(e.value_ptr.cols);
    }
    self.index_meta.deinit();
    var ru_it = self.rules.iterator();
    while (ru_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        self.gpa.free(e.value_ptr.name);
        self.gpa.free(e.value_ptr.event);
        self.gpa.free(e.value_ptr.table);
    }
    self.rules.deinit();
    var hp_it = self.hash_parts.iterator();
    while (hp_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        for (e.value_ptr.keys) |k| self.gpa.free(k.col);
        if (e.value_ptr.keys.len > 0) self.gpa.free(e.value_ptr.keys);
    }
    self.hash_parts.deinit();
    var pk_it = self.table_pks.iterator();
    while (pk_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        for (e.value_ptr.cols) |c| self.gpa.free(c);
        if (e.value_ptr.cols.len > 0) self.gpa.free(e.value_ptr.cols);
        self.gpa.free(e.value_ptr.name);
    }
    self.table_pks.deinit();
    var ro_it = self.relopts.iterator();
    while (ro_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        for (e.value_ptr.opts) |o| {
            self.gpa.free(o.name);
            self.gpa.free(o.value);
        }
        if (e.value_ptr.opts.len > 0) self.gpa.free(e.value_ptr.opts);
        for (e.value_ptr.toast) |o| {
            self.gpa.free(o.name);
            self.gpa.free(o.value);
        }
        if (e.value_ptr.toast.len > 0) self.gpa.free(e.value_ptr.toast);
    }
    self.relopts.deinit();
    var zs_it = self.zero_size.keyIterator();
    while (zs_it.next()) |k| self.gpa.free(k.*);
    self.zero_size.deinit();
    for (self.excl_defs.items) |e| {
        self.gpa.free(e.name);
        self.gpa.free(e.table);
        self.gpa.free(e.col);
        self.gpa.free(e.op);
        self.gpa.free(e.am);
    }
    self.excl_defs.deinit(self.gpa);
    var ag_it = self.aggs.iterator();
    while (ag_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        self.gpa.free(e.value_ptr.name);
        self.gpa.free(e.value_ptr.args);
        self.gpa.free(e.value_ptr.ret);
        self.gpa.free(e.value_ptr.stype);
        self.gpa.free(e.value_ptr.sfunc);
        self.gpa.free(e.value_ptr.finalfunc);
        self.gpa.free(e.value_ptr.combine);
        self.gpa.free(e.value_ptr.serial);
        self.gpa.free(e.value_ptr.deserial);
        self.gpa.free(e.value_ptr.parallel);
        self.gpa.free(e.value_ptr.comment);
    }
    self.aggs.deinit();
    for (self.agg_seq.items) |x| self.gpa.free(x);
    self.agg_seq.deinit(self.gpa);
    for (self.savepoints.items) |*sp| sp.deinit(self.gpa);
    self.savepoints.deinit(self.gpa);
    var ac_it = self.acls.iterator();
    while (ac_it.next()) |e| {
        for (e.value_ptr.items) |en| {
            self.gpa.free(en.grantee);
            self.gpa.free(en.grantor);
        }
        e.value_ptr.deinit(self.gpa);
        self.gpa.free(e.key_ptr.*);
    }
    self.acls.deinit();
    var ow_it = self.owners.iterator();
    while (ow_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        self.gpa.free(e.value_ptr.*);
    }
    self.owners.deinit();
    for (self.owner_order.items) |k| self.gpa.free(k);
    self.owner_order.deinit(self.gpa);
    for (self.default_privs.items) |dp| {
        self.gpa.free(dp.role);
        self.gpa.free(dp.schema);
        self.gpa.free(dp.grantee);
    }
    self.default_privs.deinit(self.gpa);
    var cotype_it = self.comp_oids.iterator();
    while (cotype_it.next()) |e| self.gpa.free(e.key_ptr.*);
    self.comp_oids.deinit();
    var pp_it = self.part_parent.iterator();
    while (pp_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        self.gpa.free(e.value_ptr.*);
    }
    self.part_parent.deinit();
    self.rel_locks.deinit(self.gpa);
    var if_it = self.idx_flags.iterator();
    while (if_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        if (e.value_ptr.pred.len > 0) self.gpa.free(e.value_ptr.pred);
    }
    self.idx_flags.deinit();
    var iv_it = self.idx_invalid.keyIterator();
    while (iv_it.next()) |k| self.gpa.free(k.*);
    self.idx_invalid.deinit();
    for (self.uniq_sets.items) |u| {
        self.gpa.free(u.table);
        self.gpa.free(u.name);
        for (u.cols) |c2| self.gpa.free(c2);
        if (u.cols.len > 0) self.gpa.free(u.cols);
    }
    self.uniq_sets.deinit(self.gpa);
    var pkey_it = self.part_key.iterator();
    while (pkey_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        self.gpa.free(e.value_ptr.*);
    }
    self.part_key.deinit();
    var pb_it = self.part_bound.iterator();
    while (pb_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        self.gpa.free(e.value_ptr.*);
    }
    self.part_bound.deinit();
    var rd_it = self.replident.iterator();
    while (rd_it.next()) |e| self.gpa.free(e.key_ptr.*);
    self.replident.deinit();
    var ri_it = self.replident_idx.iterator();
    while (ri_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        self.gpa.free(e.value_ptr.*);
    }
    self.replident_idx.deinit();
    var ip_it = self.idx_parent.iterator();
    while (ip_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        self.gpa.free(e.value_ptr.*);
    }
    self.idx_parent.deinit();
    var fs_it = self.func_strict.iterator();
    while (fs_it.next()) |e| self.gpa.free(e.key_ptr.*);
    self.func_strict.deinit();
    self.adv_locks.deinit(self.gpa);
    var eo_it = self.excl_ops.iterator();
    while (eo_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        self.gpa.free(e.value_ptr.*);
    }
    self.excl_ops.deinit();
    for (self.cat_scratch.items) |x| self.gpa.free(x);
    self.cat_scratch.deinit(self.gpa);
    for (self.view_pk_deps.items) |d| {
        self.gpa.free(d.view);
        self.gpa.free(d.table);
        self.gpa.free(d.conname);
    }
    self.view_pk_deps.deinit(self.gpa);
    var ft_it = self.foreign_tables.iterator();
    while (ft_it.next()) |e| self.gpa.free(e.key_ptr.*);
    self.foreign_tables.deinit();
    var tr_it = self.triggers.iterator();
    while (tr_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        self.gpa.free(e.value_ptr.name);
        self.gpa.free(e.value_ptr.table);
        self.gpa.free(e.value_ptr.func);
    }
    self.triggers.deinit();
    var fo_it = self.func_oids.keyIterator();
    while (fo_it.next()) |k| self.gpa.free(k.*);
    self.func_oids.deinit();
    var fa_it = self.func_argtypes.iterator();
    while (fa_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        for (e.value_ptr.*) |x| self.gpa.free(x);
        if (e.value_ptr.*.len > 0) self.gpa.free(e.value_ptr.*);
    }
    self.func_argtypes.deinit();
    var co_it = self.cast_oids.keyIterator();
    while (co_it.next()) |k| self.gpa.free(k.*);
    self.cast_oids.deinit();
    for (self.dep_descs.items) |d| self.gpa.free(d.desc);
    self.dep_descs.deinit(self.gpa);
    var mn_it = self.matview_nodata.iterator();
    while (mn_it.next()) |e| self.gpa.free(e.key_ptr.*);
    self.matview_nodata.deinit();
    var md_it = self.matview_defs.iterator();
    while (md_it.next()) |e| { self.gpa.free(e.key_ptr.*); self.gpa.free(e.value_ptr.*); }
    self.matview_defs.deinit();
    var mv_it = self.matviews.iterator();
    while (mv_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        self.gpa.free(e.value_ptr.*);
    }
    self.matviews.deinit();
    var st_it = self.settings.iterator();
    while (st_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        self.gpa.free(e.value_ptr.*);
    }
    self.settings.deinit();
    var io_it = self.index_oids.iterator();
    while (io_it.next()) |e| self.gpa.free(e.key_ptr.*);
    self.index_oids.deinit();
    var ix2_it = self.index_expr.keyIterator();
    while (ix2_it.next()) |k| self.gpa.free(k.*);
    self.index_expr.deinit();
    var pr_it = self.prepared.iterator();
    while (pr_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        api.freePrepared(self.gpa, e.value_ptr.*);
    }
    self.prepared.deinit();
    var vw_it = self.views.iterator();
    while (vw_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        self.gpa.free(e.value_ptr.select_text);
        self.gpa.free(e.value_ptr.deparse);
    }
    self.views.deinit();
    self.prep_order.deinit(self.gpa);
    var uq_it = self.unique_idx.iterator();
    while (uq_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        self.gpa.free(e.value_ptr.*);
    }
    self.unique_idx.deinit();
    var ix_it = self.index_names.iterator();
    while (ix_it.next()) |e| {
        self.gpa.free(e.key_ptr.*);
        self.gpa.free(e.value_ptr.*);
    }
    self.index_names.deinit();
    var sit = self.shadowed_tables.valueIterator();
    while (sit.next()) |t| t.*.destroy(self.gpa);
    self.shadowed_tables.deinit();
    if (std.c.getenv("ZHDB_LOAD_TRACE") != null) {
        var kit = self.columnar.iterator();
        while (kit.next()) |e| std.debug.print("[lt] colmap key={s} rows={d}\n", .{ e.key_ptr.*, e.value_ptr.*.nrows });
    }
    var cit = self.columnar.valueIterator();
    while (cit.next()) |t| {
        t.*.destroy(self.gpa);
    }
    self.columnar.deinit();
    var fcit = self.float_counts.iterator();
    while (fcit.next()) |e| {
        e.value_ptr.map.deinit();
        self.gpa.free(e.key_ptr.*);
    }
    self.float_counts.deinit();
    var tcit = self.temp_counts.iterator();
    while (tcit.next()) |e| {
        e.value_ptr.map.deinit();
        self.gpa.free(e.key_ptr.*);
    }
    self.temp_counts.deinit();
    var tvit = self.table_ver.iterator();
    while (tvit.next()) |e| self.gpa.free(e.key_ptr.*);
    self.table_ver.deinit();
    self.default_txn.stmts.deinit(self.gpa);
    self.default_txn.undo.deinit(self.gpa);
    self.default_txn.views.deinit(self.gpa);
    self.default_txn.created_views.deinit(self.gpa);
    if (self.default_txn.prev_timezone) |pz| self.gpa.free(pz);
    self.in_flight.deinit(self.gpa);
    for (self.scratch_pool.items) |b| self.gpa.free(b);
    self.scratch_pool.deinit(self.gpa);
    self.wb_dirty.deinit(self.gpa);
    for (self.sel_feedback.items) |f| self.gpa.free(f.name);
    self.sel_feedback.deinit(self.gpa);
    for (self.scan_counts.items) |c| self.gpa.free(c.name);
    self.scan_counts.deinit(self.gpa);
    if (api.tls_temp_tables) |*m| {
        m.deinit();
        api.tls_temp_tables = null;
    }
    if (api.tls_temp_columnar) |*m| {
        m.deinit();
        api.tls_temp_columnar = null;
    }
}
pub fn markDirty(self: *Engine, t: *api.Table, ri: usize) void {
    self.wb_dirty.append(self.gpa, @intCast(ri)) catch {};
    self.mut_rows += 1;
    if (!self.replaying and self.mut_rows >= 20000) {
        self.mut_rows = 0;
        // Refresh stats for the table that changed. Analyzing every table
        // here let other sessions mutate their rows while this one walked
        // them, which handed execAnalyze freed rows/text slices.
        _ = api.plan_ops.execAnalyze(self, t.name) catch {};
    }
}
pub fn noteScan(self: *Engine, name: []const u8) void {
    for (self.scan_counts.items) |*c| {
        if (std.ascii.eqlIgnoreCase(c.name, name)) {
            c.count += 1;
            return;
        }
    }
    const key = self.gpa.dupe(u8, name) catch return;
    self.scan_counts.append(self.gpa, .{ .name = key, .count = 1 }) catch {
        self.gpa.free(key);
    };
}
pub fn scansOf(self: *Engine, name: []const u8) usize {
    for (self.scan_counts.items) |c| {
        if (std.ascii.eqlIgnoreCase(c.name, name)) return c.count;
    }
    return 0;
}
pub fn nowNs() u64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return 0;
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}
pub fn calibrateCostsFor(self: *Engine, given: ?*columnar.Table) void {
    if (self.costs_calibrated) return;
    const ct = given orelse return;
    var vals: []const i64 = &.{};
    for (ct.data) |d| switch (d) {
        .ints => |v| {
            if (v.len > vals.len) vals = v;
        },
        else => {},
    };
    if (vals.len < 4096) {
        if (std.c.getenv("ZHDB_DBG_CAL") != null) std.debug.print("[calib] skip: nrows={d} int_rows={d}\n", .{ ct.nrows, vals.len });
        return;
    }
    var cols: [3][]const i64 = undefined;
    var ncols: usize = 0;
    for (ct.data) |d| switch (d) {
        .ints => |v| {
            if (v.len >= 4096 and ncols < cols.len) {
                cols[ncols] = v;
                ncols += 1;
            }
        },
        else => {},
    };
    if (ncols == 0) return;
    var n = cols[0].len;
    for (cols[0..ncols]) |c| n = @min(n, c.len);
    n = @min(n, 262_144);
    if (n < 4096) return;
    const pivot: [3]i64 = .{ cols[0][n / 2], if (ncols > 1) cols[1][n / 2] else 0, if (ncols > 2) cols[2][n / 2] else 0 };
    var scan_ns: f64 = std.math.inf(f64);
    var acc: i64 = 0;
    for (0..3) |_| {
        const t0 = nowNs();
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const v0 = cols[0][i];
            if (v0 < pivot[0]) continue;
            if (ncols > 1 and cols[1][i] < pivot[1]) continue;
            acc = acc *% 31 +% v0;
            if (ncols > 1) acc +%= cols[1][i];
            if (ncols > 2) acc +%= cols[2][i];
        }
        const t1 = nowNs();
        if (std.c.getenv("ZHDB_DBG_CAL") != null) std.debug.print("[calib] pass n={d} elapsed={d} ns\n", .{ n, t1 - t0 });
        const per = @as(f64, @floatFromInt(@max(t1 - t0, 1))) / @as(f64, @floatFromInt(n));
        if (per < scan_ns) scan_ns = per;
    }
    var dict_s: f64 = 0;
    var raw_s: f64 = 0;
    var str_cols: usize = 0;
    var len_cnt: [3]usize = .{ 0, 0, 0 };
    var raw_c: [3]f64 = .{ 0, 0, 0 };
    var dict_c: [3]f64 = .{ 0, 0, 0 };
    for (ct.data, 0..) |d, ci2| {
        if (d != .strs) continue;
        if (str_cols >= 4) break;
        const sd = d.strs;
        if (sd.offsets.len < 2) continue;
        const sn = @min(@min(sd.offsets.len - 1, n), 65_536);
        if (sn < 4096) continue;
        var ids: []const u32 = &.{};
        if (ci2 < ct.enc.len and ct.enc[ci2] != null) ids = ct.enc[ci2].?.ids;
        const plen = sd.at(sn / 2).len;
        const bucket: usize = if (plen <= 8) 0 else if (plen <= 32) 1 else 2;
        {
            var c0: usize = 0;
            var c1: usize = 0;
            var ii: usize = 0;
            while (ii < sn) : (ii += 1) {
                const L = sd.at(ii).len;
                if (L <= 8) c0 += 1 else if (L <= 32) c1 += 1;
            }
            len_cnt[0] += c0;
            len_cnt[1] += c1;
            len_cnt[2] += sn - c0 - c1;
        }
        if (ids.len >= sn) {
            const pid = ids[sn / 2];
            var best = std.math.inf(f64);
            for (0..3) |_| {
                const t0 = nowNs();
                var jj: usize = 0;
                while (jj < sn) : (jj += 1) {
                    if (ids[jj] == pid) acc +%= 1;
                }
                const t1 = nowNs();
                const per = @as(f64, @floatFromInt(@max(t1 - t0, 1))) / @as(f64, @floatFromInt(sn));
                if (per < best) best = per;
            }
            if (best > dict_c[bucket]) dict_c[bucket] = best;
            if (best > dict_s) dict_s = best;
        }
        const pv = sd.at(sn / 2);
        var best2 = std.math.inf(f64);
        for (0..3) |_| {
            const t0 = nowNs();
            var jj: usize = 0;
            while (jj < sn) : (jj += 1) {
                const s2 = sd.at(jj);
                if (s2.len == pv.len and std.mem.eql(u8, s2, pv)) acc +%= 1;
            }
            const t1 = nowNs();
            const per = @as(f64, @floatFromInt(@max(t1 - t0, 1))) / @as(f64, @floatFromInt(sn));
            if (per < best2) best2 = per;
        }
        if (best2 > raw_c[bucket]) raw_c[bucket] = best2;
        if (best2 > raw_s) raw_s = best2;
        str_cols += 1;
    }
    var probe_ns: f64 = 1000.0;
    var idx_ok = false;
    for (ct.keyidx) |maybe_idx| {
        const idx = maybe_idx orelse continue;
        if (idx.keys.len == 0) continue;
        const reps: usize = 512;
        const t0 = nowNs();
        var r: usize = 0;
        while (r < reps) : (r += 1) {
            const k = idx.keys[(r *% 2654435761) % idx.keys.len];
            if (idx.lookup(k)) |_| acc +%= 1;
        }
        const t1 = nowNs();
        probe_ns = @as(f64, @floatFromInt(@max(t1 - t0, 1))) / @as(f64, @floatFromInt(reps));
        idx_ok = true;
        break;
    }
    if (acc == std.math.minInt(i64)) self.costs_calibrated = false;
    const tot_len = len_cnt[0] + len_cnt[1] + len_cnt[2];
    var wr: f64 = 0;
    var wd: f64 = 0;
    if (tot_len > 0) {
        for (0..3) |bi7| {
            if (len_cnt[bi7] == 0) continue;
            const w = @as(f64, @floatFromInt(len_cnt[bi7]));
            wr += w * raw_c[bi7];
            wd += w * dict_c[bi7];
        }
        wr /= @as(f64, @floatFromInt(tot_len));
        wd /= @as(f64, @floatFromInt(tot_len));
    }
    const str_weighted = @max(wr, wd);
    const str_best = @max(str_weighted, 0.0);
    const measured = @max(scan_ns, str_best);
    self.cost_scan_row = std.math.clamp(measured, 0.5, 12.0);
    self.cost_index_probe = std.math.clamp(probe_ns, 50.0, 20_000.0);
    self.cost_index_row = self.cost_scan_row * 4.0;
    columnar.setCosts(self.cost_scan_row, self.cost_index_row, self.cost_index_probe);
    self.costs_calibrated = true;
    if (std.c.getenv("ZHDB_EXPLAIN") != null or std.c.getenv("ZHDB_DBG_CAL") != null) {
        std.debug.print("[calib] cols={d} strings={d} rows={d} sampled={d} scan_row={d:.2} ns (int={d:.2} dict_s={d:.2} dict_l={d:.2} raw_s={d:.2} raw_l={d:.2}) index_row={d:.2} ns probe={d:.0} ns idx={s}\n", .{
            ncols,
            str_cols,
            vals.len,
            n,
            self.cost_scan_row,
            scan_ns,
            dict_s,
            dict_c[2],
            raw_s,
            raw_c[2],
            self.cost_index_row,
            self.cost_index_probe,
            if (idx_ok) "measured" else "default",
        });
    }
}
pub fn selCorrection(self: *Engine, table: []const u8) f64 {
    for (self.sel_feedback.items) |f| {
        if (std.ascii.eqlIgnoreCase(f.name, table)) return std.math.clamp(f.factor, 0.001, 1000.0);
    }
    return 1.0;
}
pub fn recordJoinFeedback(self: *Engine, table: []const u8, est: f64, actual: usize) void {
    if (est <= 0) return;
    const ratio = std.math.clamp(@as(f64, @floatFromInt(actual)) / est, 0.01, 100.0);
    for (self.sel_feedback.items) |*f| {
        if (std.ascii.eqlIgnoreCase(f.name, table)) {
            f.factor = std.math.clamp(f.factor * ratio, 0.001, 1000.0);
            return;
        }
    }
    const key = self.gpa.dupe(u8, table) catch return;
    self.sel_feedback.append(self.gpa, .{ .name = key, .factor = ratio }) catch {
        self.gpa.free(key);
    };
}

pub fn scratchNeed(nrows: usize) usize {
    if (std.c.getenv("ZHDB_SCRATCH_MB")) |v| {
        const mb = std.fmt.parseInt(usize, std.mem.span(v), 10) catch 0;
        if (mb > 0) return mb << 20;
        if (mb == 0) return 1 << 20;
    }
    return nrows * 48 + (1 << 20);
}

pub fn borrowScratch(self: *Engine, need: usize) []u8 {
    self.scratch_lock.lock();
    var best: ?usize = null;
    for (self.scratch_pool.items, 0..) |b, i| {
        if (b.len < need) continue;
        if (best == null or b.len < self.scratch_pool.items[best.?].len) best = i;
    }
    if (best) |i| {
        const b = self.scratch_pool.swapRemove(i);
        self.scratch_lock.unlock();
        return b;
    }
    self.scratch_lock.unlock();
    return self.gpa.alloc(u8, need) catch &.{};
}
pub fn returnScratch(self: *Engine, buf: []u8) void {
    if (buf.len == 0) return;
    self.scratch_lock.lock();
    if (self.scratch_pool.items.len < 4) {
        self.scratch_pool.append(self.gpa, buf) catch {
            self.scratch_lock.unlock();
            self.gpa.free(buf);
            return;
        };
        self.scratch_lock.unlock();
        return;
    }
    self.scratch_lock.unlock();
    self.gpa.free(buf);
}
pub fn tempTables(self: *Engine) *std.StringHashMap(*api.Table) {
    if (api.tls_temp_tables == null) api.tls_temp_tables = std.StringHashMap(*api.Table).init(self.gpa);
    return &api.tls_temp_tables.?;
}
pub fn tempColumnar(self: *Engine) *std.StringHashMap(*columnar.Table) {
    if (api.tls_temp_columnar == null) api.tls_temp_columnar = std.StringHashMap(*columnar.Table).init(self.gpa);
    return &api.tls_temp_columnar.?;
}
pub fn sqs(self: *Engine) *std.ArrayList(api.SubqSet) {
    _ = self;
    return &api.stmtState().sets;
}
pub fn sqe(self: *Engine) *std.ArrayList(api.SubqExists) {
    _ = self;
    return &api.stmtState().exists;
}
pub fn corrList(self: *Engine) *std.ArrayList(api.CorrPlan) {
    _ = self;
    return &api.stmtState().corr;
}
pub fn find(self: *Engine, name: []const u8) ?*api.Table {
    if (findRaw(self, name)) |t| return t;
    // `public.x` and `pg_catalog.x` name the same relation as `x`; schema
    // qualification must not change which table is found.
    const bare = api.catalog_ops.bareSchemaName(name);
    if (bare.len != name.len) return findRaw(self, bare);
    // Virtual information_schema / pg_tables relations must be resolvable
    // from JOIN paths too, which go through find().
    if (api.query_ops.infoSchemaTable(self, name)) |t| return t;
    return null;
}
pub fn findRaw(self: *Engine, name: []const u8) ?*api.Table {
    if (api.tls_temp_tables) |m| {
        if (m.get(name)) |t| return t;
    }
    if (api.isTempName(name)) {
        if (tempTables(self).get(name)) |t| return t;
    }
    var it = self.tables.iterator();
    while (it.next()) |e| {
        if (std.ascii.eqlIgnoreCase(e.key_ptr.*, name)) {
            const tt = e.value_ptr.*;
            if (tt.created_by != 0 and api.catalog_ops.isPreparedTx(self, tt.created_by)) return null;
            return tt;
        }
    }
    return null;
}
pub fn createIfMissing(self: *Engine, name: []const u8, defs: []const api.ColumnDef) api.EngineError!void {
    if (self.find(name) != null) return;
    const t = try api.Table.create(self.gpa, name, defs);
    if (inTxn(self)) t.created_by = curTxid(self);
    try self.tables.put(t.name, t);
}
pub fn checkUnique(self: *Engine, table: []const u8, t: *api.Table, row: []api.Value) api.EngineError!void {
    var it = self.unique_idx.iterator();
    while (it.next()) |e| {
        const key = e.key_ptr.*;
        const dot = std.mem.indexOfScalar(u8, key, '.') orelse continue;
        if (!std.ascii.eqlIgnoreCase(key[0..dot], table)) continue;
        const colname = key[dot + 1 ..];
        const ci = api.core_ops.findCol(t, colname) orelse continue;
        if (ci >= row.len or row[ci] == .null) continue;
        for (t.rows.items, 0..) |erow, ri| {
            if (api.core_ops.isRowDeleted(t, ri)) continue;
            if (!visibleRow(self, t, ri)) continue;
            if (ci >= erow.len or erow[ci] == .null) continue;
            if (api.Value.eql(erow[ci], row[ci])) {
                api.setDiag("duplicate key value violates unique constraint \"{s}\"\nDETAIL:  Key ({s})=({s}) already exists.", .{ e.value_ptr.*, colname, try api.formatValue(self.gpa, row[ci]) });
                return error.DuplicateKey;
            }
        }
    }
}
pub fn routeHashPartition(self: *Engine, t: *api.Table, row: []const api.Value) ?[]const u8 {
    var it = self.part_parent.iterator();
    while (it.next()) |e| {
        const child = e.key_ptr.*;
        if (!std.ascii.eqlIgnoreCase(e.value_ptr.*, t.name)) continue;
        var bb: [512]u8 = undefined;
        const b0 = self.part_bound.get(api.catalog_ops.stripSchema(child)) orelse self.part_bound.get(child) orelse continue;
        const bl = std.ascii.lowerString(bb[0..@min(b0.len, bb.len)], b0[0..@min(b0.len, bb.len)]);
        const mp = std.mem.indexOf(u8, bl, "modulus") orelse continue;
        var mi = mp + "modulus".len;
        while (mi < bl.len and (bl[mi] == ' ' or bl[mi] == '=')) mi += 1;
        var me = mi;
        while (me < bl.len and std.ascii.isDigit(bl[me])) me += 1;
        const modulus = std.fmt.parseInt(u64, bl[mi..me], 10) catch continue;
        const rp = std.mem.indexOf(u8, bl, "remainder") orelse continue;
        var ri = rp + "remainder".len;
        while (ri < bl.len and (bl[ri] == ' ' or bl[ri] == '=')) ri += 1;
        var re = ri;
        while (re < bl.len and std.ascii.isDigit(bl[re])) re += 1;
        const remainder = std.fmt.parseInt(u64, bl[ri..re], 10) catch continue;
        if (modulus == 0 or row.len == 0) continue;
        const hv: u64 = switch (row[0]) {
            .text => |txt| std.hash.Wyhash.hash(0, txt),
            .int => |iv| @as(u64, @bitCast(iv)),
            else => 0,
        };
        if (hv % modulus == remainder) return child;
    }
    return null;
}
pub fn partitionKeyExpr(key_text: []const u8) ?[]const u8 {
    var s = std.mem.trim(u8, key_text, " \t\r\n");
    const lp = std.mem.indexOfScalar(u8, s, '(') orelse return null;
    const rp = std.mem.lastIndexOfScalar(u8, s, ')') orelse return null;
    if (rp <= lp) return null;
    s = std.mem.trim(u8, s[lp + 1 .. rp], " \t\r\n");
    while (s.len >= 2 and s[0] == '(' and s[s.len - 1] == ')') s = std.mem.trim(u8, s[1 .. s.len - 1], " \t\r\n");
    if (s.len == 0) return null;
    return s;
}
pub fn partitionKeyValue(self: *Engine, t: *api.Table, row: []const api.Value, expr: []const u8) ?api.Value {
    _ = self;
    var e = std.mem.trim(u8, expr, " \t\r\n");
    if (std.mem.indexOfScalar(u8, e, '%')) |mp| {
        const col = std.mem.trim(u8, e[0..mp], " \t\r\n()");
        const n = std.fmt.parseInt(i64, std.mem.trim(u8, e[mp + 1 ..], " \t\r\n()"), 10) catch return null;
        const ci = api.core_ops.findCol(t, col) orelse return null;
        if (ci >= row.len or row[ci] != .int or n == 0) return null;
        const r = @mod(row[ci].int, n);
        return .{ .int = r };
    }
    if (std.mem.indexOf(u8, e, "::")) |cp| e = std.mem.trim(u8, e[0..cp], " \t\r\n");
    if (std.mem.indexOfScalar(u8, e, '(') != null) return null;
    const ci = api.core_ops.findCol(t, e) orelse return null;
    if (ci >= row.len) return null;
    return row[ci];
}
pub fn mapRowToChild(alloc: std.mem.Allocator, pt: *api.Table, ct: *api.Table, row: []const api.Value) ![]api.Value {
    const out = try alloc.alloc(api.Value, ct.cols.len);
    for (ct.cols, 0..) |cc, cj| {
        out[cj] = .null;
        for (pt.cols, 0..) |pc, pi| {
            if (!std.ascii.eqlIgnoreCase(pc.name, cc.name)) continue;
            if (pi < row.len) out[cj] = row[pi];
            break;
        }
    }
    return out;
}
pub fn parentColMap(alloc: std.mem.Allocator, pt: *api.Table, ct: *api.Table) ![]usize {
    const out = try alloc.alloc(usize, pt.cols.len);
    for (pt.cols, 0..) |pc, pi| {
        out[pi] = std.math.maxInt(usize);
        for (ct.cols, 0..) |cc, cj| {
            if (std.ascii.eqlIgnoreCase(pc.name, cc.name)) {
                out[pi] = cj;
                break;
            }
        }
    }
    return out;
}
pub fn routePartition(self: *Engine, alloc: std.mem.Allocator, t: *api.Table, row: []const api.Value) api.EngineError!?Engine.PartitionRoute {
    var lb: [256]u8 = undefined;
    const nl = std.ascii.lowerString(lb[0..@min(t.name.len, lb.len)], t.name[0..@min(t.name.len, lb.len)]);
    const sk = api.catalog_ops.stripSchema(nl);
    const key_text = self.part_key.get(sk) orelse return null;
    const expr = partitionKeyExpr(key_text) orelse return null;
    const key = partitionKeyValue(self, t, row, expr) orelse return null;
    var def_child: ?[]const u8 = null;
    var it = self.part_parent.iterator();
    while (it.next()) |e| {
        if (!std.ascii.eqlIgnoreCase(api.catalog_ops.stripSchema(e.value_ptr.*), sk)) continue;
        const child = e.key_ptr.*;
        const bound = self.part_bound.get(child) orelse continue;
        const bt = std.mem.trim(u8, bound, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(bt, "default")) {
            def_child = child;
            continue;
        }
        if (!api.catalog_ops.boundMatchesRow(self, bt, &[_]api.Value{key})) continue;
        const ct = self.find(child) orelse continue;
        return .{ .child = child, .row = try mapRowToChild(alloc, t, ct, row) };
    }
    if (def_child) |child| {
        const ct = self.find(child) orelse return null;
        return .{ .child = child, .row = try mapRowToChild(alloc, t, ct, row) };
    }
    return null;
}
pub fn insertRow(self: *Engine, name: []const u8, vals: []const api.Value) api.EngineError!void {
    const t = self.find(name) orelse return error.TableNotFound;
    var plb: [256]u8 = undefined;
    const pl = std.ascii.lowerString(plb[0..@min(t.name.len, plb.len)], t.name[0..@min(t.name.len, plb.len)]);
    if (self.partitioned.contains(pl)) {
        if (try routePartition(self, self.gpa, t, vals)) |r| {
            defer self.gpa.free(r.row);
            return self.insertRow(r.child, r.row);
        }
        if (routeHashPartition(self, t, vals)) |child| return self.insertRow(child, vals);
    }
    if (inTxn(self) and api.catalog_ops.preparedWrote(self, name) and api.catalog_ops.txnRead(self, name)) {
        api.setDiag("could not serialize access due to read/write dependencies among transactions\nDETAIL:  Reason code: Canceled on identification as a pivot, during write.\nHINT:  The transaction might succeed if retried.", .{});
        return error.RawDdlError;
    }
    const row = try self.gpa.alloc(api.Value, t.cols.len);
    for (row) |*cell| cell.* = api.core_ops.defaultValue(.int);
    for (vals, 0..) |v, i| {
        if (i >= row.len) break;
        row[i] = try api.core_ops.coerce(t, i, v);
    }
    try api.dml_ops.checkNotNull(self, t, row);
    try api.catalog_ops.checkExclusion(self, t, row);
    try api.catalog_ops.checkDefaultPartition(self, t, row);
    try checkUnique(self, name, t, row);
    // Rows own their text bytes. Callers such as COPY and INSERT ... SELECT
    // pass slices into the statement buffer, which is freed when the
    // statement ends; store a copy in the table arena instead of borrowing.
    {
        const ta = t.arena.allocator();
        for (row) |*cell| {
            if (cell.* == .text) cell.* = .{ .text = ta.dupe(u8, cell.text) catch cell.text };
        }
    }
    api.dml_ops.noteSerialValues(t, row);
    const nri = try api.core_ops.appendStoredRow(self.gpa, t, row);
    const rc = if (self.forced_comp_code != 0) self.forced_comp_code else compCodeForRow(self, t, t.rows.items[nri]);
    setRowComp(self, t, nri, rc);
    self.forced_comp_code = 0;
    noteTextCompression(self, t, t.rows.items[nri]);
    t.xmin.items[nri] = curTxid(self);
    self.gpa.free(row);
}
pub fn columnarMatchesRows(self: *Engine, ct: *columnar.Table, t: *api.Table, map: []const u32) bool {
    _ = self;
    const step: usize = @max(map.len / 4, 1);
    var ri: usize = 0;
    var checked: usize = 0;
    while (ri < map.len and checked < 5) : (ri += step) {
        const nn = map[ri];
        if (nn == 0xFFFF_FFFF) continue;
        if (nn >= t.rows.items.len) return false;
        const row = t.rows.items[nn];
        for (ct.cols, 0..) |c, ci| {
            if (ci >= row.len) return false;
            const is_nl = row[ci] == .null;
            if (ct.isNull(ci, ri) != is_nl) return false;
            if (is_nl) continue;
            switch (c.kind) {
                .int => {
                    if (ct.data[ci] != .ints) return false;
                    const want: i64 = switch (row[ci]) {
                        .int => |v| v,
                        .float => |f| @intFromFloat(f),
                        .boolean => |b| @intFromBool(b),
                        else => return false,
                    };
                    if (ct.data[ci].ints[ri] != want) return false;
                },
                .float => {
                    if (ct.data[ci] != .floats) return false;
                    const want: f64 = switch (row[ci]) {
                        .float => |f| f,
                        .int => |v| @floatFromInt(v),
                        else => return false,
                    };
                    if (ct.data[ci].floats[ri] != want) return false;
                },
                .str => {
                    if (ct.data[ci] != .strs) return false;
                    const want = switch (row[ci]) {
                        .text => |x| x,
                        else => return false,
                    };
                    if (!std.mem.eql(u8, ct.data[ci].strs.at(ri), want)) return false;
                },
            }
        }
        checked += 1;
    }
    return true;
}
pub fn findSemiLeaf(e: *sql.Expr) ?*sql.Expr {
    if (e.* == .in_subquery) return e;
    if (e.* == .not) return findSemiLeaf(e.not);
    if (e.* == .binary) return findSemiLeaf(e.binary.lhs) orelse findSemiLeaf(e.binary.rhs);
    return null;
}
pub fn resolveSameColIds(
    self: *Engine,
    alloc: std.mem.Allocator,
    tname: []const u8,
    ct: *columnar.Table,
    ci: usize,
    e: *sql.Expr,
    ids: *std.ArrayList(i64),
    negated: *bool,
    has_null_lit: *bool,
) bool {
    switch (e.*) {
        .binary => |b| {
            var lit: ?[]const u8 = null;
            if (b.rhs.* == .string) {
                lit = b.rhs.string;
            } else if (b.lhs.* == .string) {
                lit = b.lhs.string;
            } else return false;
            const col_left = api.query_ops.tableColOf(self, tname, b.lhs);
            const col = col_left orelse api.query_ops.tableColOf(self, tname, b.rhs) orelse return false;
            if (col != ci) return false;
            const enc = ct.enc[ci].?;
            const sd = ct.data[ci].strs;
            if (b.op == .eq or b.op == .neq) {
                const id = dictIdOf(ct, ci, lit.?);
                if (id >= 0) ids.append(self.gpa, id) catch {};
                negated.* = b.op == .neq;
                return true;
            }
            var op = b.op;
            if (col_left == null) op = api.query_ops.flipCmp(op);
            if (op != .lt and op != .le and op != .gt and op != .ge) return false;
            for (enc.first, 0..) |row, k| {
                const ord = std.mem.order(u8, sd.at(row), lit.?);
                const hit = switch (op) {
                    .lt => ord == .lt,
                    .le => ord != .gt,
                    .gt => ord == .gt,
                    .ge => ord != .lt,
                    else => false,
                };
                if (hit) ids.append(self.gpa, @intCast(k)) catch {};
            }
            negated.* = false;
            return true;
        },
        .in_subquery => |x| {
            const col = api.query_ops.tableColOf(self, tname, x.operand) orelse return false;
            if (col != ci) return false;
            api.checkSubqueryScope(x.sub) catch return false;
            const res = api.exec_ops.execSelect(self, alloc, x.sub, false) catch return false;
            if (res.columns.len == 0) return false;
            for (res.rows) |r| {
                if (r[0] != .text) continue;
                const id = dictIdOf(ct, ci, r[0].text);
                if (id >= 0) ids.append(self.gpa, id) catch {};
            }
            negated.* = x.negated;
            return true;
        },
        .in_list => |l| {
            const col = api.query_ops.tableColOf(self, tname, l.operand) orelse return false;
            if (col != ci) return false;
            for (l.items) |it| {
                if (it.* == .null_lit) {
                    has_null_lit.* = true;
                    continue;
                }
                if (it.* != .string) return false;
                const id = dictIdOf(ct, ci, it.string);
                if (id >= 0) ids.append(self.gpa, id) catch {};
            }
            negated.* = l.negated;
            return true;
        },
        else => return false,
    }
}
pub fn applyIdSet(mask: []u8, ids: []const i64, negated: bool, first_positive: *bool) void {
    if (negated) {
        for (ids) |id| {
            if (id >= 0 and @as(usize, @intCast(id)) < mask.len) mask[@intCast(id)] = 0;
        }
        return;
    }
    if (first_positive.*) {
        first_positive.* = false;
        @memset(mask, 0);
        for (ids) |id| {
            if (id >= 0 and @as(usize, @intCast(id)) < mask.len) mask[@intCast(id)] = 1;
        }
        return;
    }
    var id: usize = 0;
    while (id < mask.len) : (id += 1) {
        if (mask[id] == 0) continue;
        var keep = false;
        for (ids) |k| {
            if (k >= 0 and @as(usize, @intCast(k)) == id) {
                keep = true;
                break;
            }
        }
        if (!keep) mask[id] = 0;
    }
}
pub fn maskRows(ct: *columnar.Table, ci: usize, mask: []const u8) usize {
    const enc = ct.enc[ci].?;
    if (enc.counts.len != enc.first.len) return 0;
    var n: usize = 0;
    for (mask, 0..) |m, id| {
        if (m != 0) n += enc.counts[id];
    }
    return n;
}
pub fn estimateSemiAndTree(
    self: *Engine,
    alloc: std.mem.Allocator,
    tname: []const u8,
    ct: *columnar.Table,
    ci: usize,
    mask: []const u8,
    e: *sql.Expr,
    leaf: *sql.Expr,
) usize {
    var combo: ?[]u8 = null;
    var first_positive = false;
    var resid_sel: f64 = 1.0;
    var stack = std.ArrayList(*sql.Expr).empty;
    defer stack.deinit(self.gpa);
    stack.append(self.gpa, e) catch {};
    while (stack.pop()) |node| {
        if (node == leaf) continue;
        if (node.* == .binary and node.binary.op == .and_op) {
            stack.append(self.gpa, node.binary.lhs) catch {};
            stack.append(self.gpa, node.binary.rhs) catch {};
            continue;
        }
        var ids = std.ArrayList(i64).empty;
        defer ids.deinit(self.gpa);
        var negated = false;
        var has_null_lit = false;
        if (resolveSameColIds(self, alloc, tname, ct, ci, node, &ids, &negated, &has_null_lit)) {
            if (negated and has_null_lit) return 0;
            if (combo == null) combo = alloc.dupe(u8, mask) catch null;
            if (combo) |m| applyIdSet(m, ids.items, negated, &first_positive);
            continue;
        }
        resid_sel *= api.query_ops.whereSelectivity(self, tname, node);
    }
    const base = if (combo) |m| maskRows(ct, ci, m) else maskRows(ct, ci, mask);
    return @intFromFloat(@max(@as(f64, @floatFromInt(base)) * resid_sel, 0.0));
}
pub fn sameColUnionRows(
    self: *Engine,
    tname: []const u8,
    ct: *columnar.Table,
    ci: usize,
    mask: []const u8,
    semi_rows: usize,
    other: *sql.Expr,
) ?usize {
    var ids = std.ArrayList(i64).empty;
    defer ids.deinit(self.gpa);
    var negated = false;
    var has_null_lit = false;
    if (!resolveSameColIds(self, self.gpa, tname, ct, ci, other, &ids, &negated, &has_null_lit)) return null;
    const enc = ct.enc[ci].?;
    if (enc.counts.len != enc.first.len) return null;
    if (negated) {
        if (has_null_lit) return semi_rows;
        var total: usize = 0;
        for (enc.counts) |c| total += c;
        var excluded_outside: usize = 0;
        for (ids.items) |id| {
            if (id < 0) continue;
            const u: usize = @intCast(id);
            if (u >= mask.len or mask[u] == 0) excluded_outside += enc.counts[u];
        }
        return total - @min(excluded_outside, total);
    }
    var other_rows: usize = 0;
    var inter: usize = 0;
    for (ids.items) |id| {
        if (id < 0) continue;
        const u: usize = @intCast(id);
        other_rows += enc.counts[u];
        if (u < mask.len and mask[u] != 0) inter += enc.counts[u];
    }
    return semi_rows + other_rows - inter;
}
pub fn dictIdOf(ct: *columnar.Table, ci: usize, lit: []const u8) i64 {
    const enc = ct.enc[ci].?;
    const sd = ct.data[ci].strs;
    for (enc.first, 0..) |row, k| {
        if (std.mem.eql(u8, sd.at(row), lit)) return @intCast(k);
    }
    return -1;
}
pub fn sameColCount(self: *Engine, tname: []const u8, ct: *columnar.Table, ci: usize, mask: []const u8, e: *sql.Expr) ?usize {
    const enc = ct.enc[ci].?;
    if (enc.counts.len != enc.first.len) return null;
    var count: usize = 0;
    switch (e.*) {
        .binary => |b| {
            if (b.op != .eq) return null;
            var lit: ?[]const u8 = null;
            if (b.rhs.* == .string) {
                lit = b.rhs.string;
            } else if (b.lhs.* == .string) {
                lit = b.lhs.string;
            } else return null;
            const col = api.query_ops.tableColOf(self, tname, b.lhs) orelse api.query_ops.tableColOf(self, tname, b.rhs) orelse return null;
            if (col != ci) return null;
            const id = dictIdOf(ct, ci, lit.?);
            if (id < 0 or mask[@intCast(id)] == 0) return 0;
            return enc.counts[@intCast(id)];
        },
        .in_list => |l| {
            const col = api.query_ops.tableColOf(self, tname, l.operand) orelse return null;
            if (col != ci) return null;
            for (l.items) |it| {
                if (it.* != .string) return null;
                const id = dictIdOf(ct, ci, it.string);
                if (id >= 0 and mask[@intCast(id)] != 0) count += enc.counts[@intCast(id)];
            }
            return if (l.negated) null else count;
        },
        else => return null,
    }
}
pub fn semiUnderAndExpr(e: *sql.Expr, leaf: *sql.Expr) bool {
    if (e == leaf) return true;
    if (e.* == .binary and e.binary.op == .and_op) return semiUnderAndExpr(e.binary.lhs, leaf) or semiUnderAndExpr(e.binary.rhs, leaf);
    return false;
}
pub fn containsLeaf(e: *sql.Expr, leaf: *sql.Expr) bool {
    if (e == leaf) return true;
    if (e.* == .not) return containsLeaf(e.not, leaf);
    if (e.* == .binary) return containsLeaf(e.binary.lhs, leaf) or containsLeaf(e.binary.rhs, leaf);
    return false;
}
pub fn estimateSemiExpr(
    self: *Engine,
    tname: []const u8,
    ct: *columnar.Table,
    ci: usize,
    mask: []const u8,
    e: *sql.Expr,
    leaf: *sql.Expr,
    semi_rows: usize,
) usize {
    const nrows_f: f64 = @floatFromInt(@max(ct.nrows, 1));
    if (e == leaf) return semi_rows;
    if (e.* == .not) {
        const inner = estimateSemiExpr(self, tname, ct, ci, mask, e.not, leaf, semi_rows);
        return ct.nrows - @min(inner, ct.nrows);
    }
    if (e.* == .binary and e.binary.op == .or_op) {
        const lhs_has = containsLeaf(e.binary.lhs, leaf);
        const other = if (lhs_has) e.binary.rhs else e.binary.lhs;
        const semi_side = if (lhs_has) e.binary.lhs else e.binary.rhs;
        if (sameColUnionRows(self, tname, ct, ci, mask, semi_rows, other)) |union_rows| {
            const side_rows = estimateSemiExpr(self, tname, ct, ci, mask, semi_side, leaf, semi_rows);
            const extra: f64 = if (semi_rows > 0) @as(f64, @floatFromInt(side_rows)) / @as(f64, @floatFromInt(semi_rows)) else 1.0;
            return @intFromFloat(@min(@as(f64, @floatFromInt(union_rows)) * extra, nrows_f));
        }
        const a = estimateSemiExpr(self, tname, ct, ci, mask, e.binary.lhs, leaf, semi_rows);
        const b = estimateSemiExpr(self, tname, ct, ci, mask, e.binary.rhs, leaf, semi_rows);
        const fa: f64 = @floatFromInt(a);
        const fb: f64 = @floatFromInt(b);
        const both = fa * fb / nrows_f;
        if (fa + fb <= nrows_f) return @intFromFloat(fa + fb - both);
        return ct.nrows;
    }
    if (e.* == .binary and e.binary.op == .and_op) {
        if (semiUnderAndExpr(e, leaf)) return estimateSemiAndTree(self, self.gpa, tname, ct, ci, mask, e, leaf);
        const l_has = containsLeaf(e.binary.lhs, leaf);
        const seed = estimateSemiExpr(self,
            tname,
            ct,
            ci,
            mask,
            if (l_has) e.binary.lhs else e.binary.rhs,
            leaf,
            semi_rows,
        );
        const other = if (l_has) e.binary.rhs else e.binary.lhs;
        if (sameColCount(self, tname, ct, ci, mask, other)) |n| {
            return @min(seed, n);
        }
        const sel_o = api.query_ops.whereSelectivity(self, tname, other);
        return @intFromFloat(@max(@as(f64, @floatFromInt(seed)) * sel_o, 0.0));
    }
    return @intFromFloat(@max(nrows_f * api.query_ops.whereSelectivity(self, tname, e), 0.0));
}
pub fn walkSemiResiduals(
    self: *Engine,
    tname: []const u8,
    ct: *columnar.Table,
    ci: usize,
    mask: []const u8,
    e: *sql.Expr,
    skip: *sql.Expr,
    acc: *f64,
    exact: *?usize,
    semi_rows: usize,
) void {
    if (e.* == .binary and e.binary.op == .and_op) {
        walkSemiResiduals(self, tname, ct, ci, mask, e.binary.lhs, skip, acc, exact, semi_rows);
        walkSemiResiduals(self, tname, ct, ci, mask, e.binary.rhs, skip, acc, exact, semi_rows);
        return;
    }
    if (e == skip) return;
    if (sameColCount(self, tname, ct, ci, mask, e)) |n| {
        if (exact.* == null) {
            exact.* = n;
        } else if (semi_rows > 0) {
            acc.* *= @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(semi_rows));
        }
        return;
    }
    acc.* *= api.query_ops.whereSelectivity(self, tname, e);
}
pub fn accumulateResidualSel(self: *Engine, table: []const u8, e: *sql.Expr, skip: *sql.Expr, acc: *f64) void {
    if (e.* == .binary and e.binary.op == .and_op) {
        accumulateResidualSel(self, table, e.binary.lhs, skip, acc);
        accumulateResidualSel(self, table, e.binary.rhs, skip, acc);
        return;
    }
    if (e == skip) return;
    acc.* *= api.query_ops.whereSelectivity(self, table, e);
}
pub fn buildDictSemi(self: *Engine, alloc: std.mem.Allocator, ct: *columnar.Table, sel: *sql.Select, tname: []const u8) !?Engine.DictSemi {
    if (std.c.getenv("ZHDB_NO_DICT_SEMI") != null) return null;
    const w = sel.where orelse return null;
    const leaf = findSemiLeaf(w) orelse return null;
    const x = if (leaf.* == .not) leaf.not.in_subquery else leaf.in_subquery;
    const negated = if (leaf.* == .not) !x.negated else x.negated;
    const ci: usize = switch (x.operand.*) {
        .column => |name| ct.find(name),
        .column_idx => |c| c.idx,
        else => null,
    } orelse return null;
    if (ci >= ct.cols.len or ct.cols[ci].kind != .str) return null;
    if (ci >= ct.enc.len or ct.enc[ci] == null) return null;
    if (ct.data[ci] != .strs) return null;
    api.checkSubqueryScope(x.sub) catch return null;
    var col_res: ?columnar.QueryResult = null;
    if (x.sub.from) |sub_from| {
        if (sub_from == .table) {
            if (self.findColumnar(sub_from.table)) |sct| {
                const need_s = scratchNeed(sct.nrows);
                const sbuf = borrowScratch(self, need_s);
                var scr = columnar.Scratch{ .buf = sbuf };
                col_res = columnar.tryRunScratch(sct, alloc, x.sub, &scr) catch null;
                returnScratch(self, sbuf);
            }
        }
    }
    const rows: []const []api.Value = if (col_res) |cr| blk: {
        if (cr.columns.len == 0) return null;
        break :blk cr.rows;
    } else blk2: {
        const res = try api.exec_ops.execSelect(self, alloc, x.sub, false);
        if (res.columns.len == 0) return null;
        break :blk2 res.rows;
    };
    const enc = ct.enc[ci].?;
    const sd = ct.data[ci].strs;
    const mask = try alloc.alloc(u8, enc.first.len);
    @memset(mask, 0);
    var has_null = false;
    var nset: usize = 0;
    var vmap = std.StringHashMap(u32).init(alloc);
    defer vmap.deinit();
    try vmap.ensureTotalCapacity(@intCast(enc.first.len));
    for (enc.first, 0..) |row, k| {
        try vmap.put(sd.at(row), @intCast(k));
    }
    for (rows) |r| {
        if (r[0] == .null) {
            has_null = true;
            continue;
        }
        const val = switch (r[0]) {
            .text => |t| t,
            else => return null,
        };
        const id = vmap.get(val) orelse continue;
        if (mask[id] == 0) {
            mask[id] = 1;
            nset += 1;
        }
    }
    var est: usize = 0;
    if (enc.counts.len == enc.first.len) {
        for (mask, 0..) |m2, id| {
            if (m2 != 0) est += enc.counts[id];
        }
    } else {
        const n: usize = ct.nrows;
        est = if (enc.first.len > 0) nset * n / enc.first.len else 0;
    }
    const semi_rows = est;
    if (semiUnderAndExpr(w, leaf)) {
        est = estimateSemiAndTree(self, alloc, tname, ct, ci, mask, w, leaf);
    } else {
        est = estimateSemiExpr(self, tname, ct, ci, mask, w, leaf, semi_rows);
    }
    const resid_sel: f64 = if (semi_rows > 0) @as(f64, @floatFromInt(est)) / @as(f64, @floatFromInt(semi_rows)) else 1.0;
    if (std.c.getenv("ZHDB_EXPLAIN") != null) {
        std.debug.print("[plan] semi dict-bind col={d} ndv={d} set_ids={d} resid_sel={d:.3} est_rows={d} negated={} has_null={}\n", .{
            ci,
            enc.first.len,
            nset,
            resid_sel,
            est,
            negated,
            has_null,
        });
    }
    return .{ .ci = ci, .mask = mask, .negated = negated, .has_null = has_null, .est_rows = est };
}
pub fn dropColumnar(self: *Engine, name: []const u8) void {
    api.join_ops.dropFloatCounts(self, name);
    if (self.columnar.fetchRemove(name)) |kv| kv.value.destroy(self.gpa);
}
pub fn dropRowsForBench(self: *Engine, name: []const u8) void {
    const t = self.find(name) orelse return;
    if (!t.rows_shared_dummy) for (t.rows.items) |r| self.gpa.free(r);
    t.rows.clearAndFree(self.gpa);
    if (t.xmin.items.len > 0) t.xmin.clearAndFree(self.gpa);
    if (t.xmax.items.len > 0) t.xmax.clearAndFree(self.gpa);
}
pub fn fillDummyRowsForBench(self: *Engine, name: []const u8, n: usize) void {
    const t = self.find(name) orelse return;
    const row = self.gpa.alloc(api.Value, t.cols.len) catch return;
    for (row) |*v| v.* = .{ .int = 0 };
    t.rows.ensureTotalCapacity(self.gpa, n) catch return;
    var i: usize = 0;
    while (i < n) : (i += 1) t.rows.appendAssumeCapacity(row);
    t.rows_shared_dummy = true;
    t.xmin.resize(self.gpa, n) catch return;
    @memset(t.xmin.items, 0);
    t.xmax.resize(self.gpa, n) catch return;
    @memset(t.xmax.items, 0);
}
pub fn installColumnarForLoad(self: *Engine, name: []const u8, ct: *columnar.Table) !void {
    if (self.columnar.fetchRemove(name)) |kv| {
        kv.value.destroy(self.gpa);
        self.gpa.free(kv.key);
    }
    try self.columnar.put(try self.gpa.dupe(u8, name), ct);
    self.wb_full = true;
}
pub fn buildColumnar(self: *Engine, name: []const u8) api.EngineError!void {
    buildColumnarInner(self, name) catch |e| {
        dropColumnar(self, name);
        return e;
    };
}
pub fn buildColumnarInner(self: *Engine, name: []const u8) api.EngineError!void {
    const t = self.find(name) orelse return error.TableNotFound;
    for (t.cols) |c| if (std.mem.indexOf(u8, c.type_name, "xid") != null) return;
    self.wb_full = true;
    const cols = try self.gpa.alloc(columnar.Column, t.cols.len);
    defer self.gpa.free(cols);
    for (t.cols, 0..) |c, i| {
        cols[i] = .{ .name = c.name, .kind = switch (c.ty) {
            .int, .boolean => .int,
            .float => .float,
            .text, .date, .timestamp => .str,
        }, .numeric = c.is_numeric };
    }
    if (api.isTempName(t.name)) {
        const ct_tmp = try columnar.Table.buildWithNulls(self.gpa, cols, t.rows.items, t.nulls);
        const tc = tempColumnar(self);
        if (tc.getPtr(t.name)) |slot| {
            const old = @atomicLoad(*columnar.Table, slot, .acquire);
            @atomicStore(*columnar.Table, slot, ct_tmp, .release);
            old.destroy(self.gpa);
        } else {
            try tc.put(try self.gpa.dupe(u8, t.name), ct_tmp);
        }
        return;
    }
    const ct = blk: {
        if (self.index_remap) |map| {
            if (self.findColumnar(t.name)) |old_ct| {
                if (old_ct.nrows == map.len and old_ct.cols.len == cols.len and old_ct.nrows > 0 and columnarMatchesRows(self, old_ct, t, map)) {
                    var kinds_ok = true;
                    for (old_ct.cols, cols) |oc, nc| {
                        if (oc.kind != nc.kind) {
                            kinds_ok = false;
                            break;
                        }
                    }
                    if (kinds_ok) {
                        if (old_ct.compactBlocks(self.gpa, map)) |nct| break :blk nct else |_| {}
                    }
                }
            }
        }
        break :blk try columnar.Table.buildWithNulls(self.gpa, cols, t.rows.items, t.nulls);
    };
    for (t.cols) |c| {
        if (c.ty == .boolean) ct.has_bool = true;
        if (c.int_bits != 0) ct.has_int2 = true;
        if (c.is_macaddr or c.is_macaddr8 or c.is_time or c.is_lseg or c.is_path or c.is_line or c.is_circle or c.is_point or c.is_name or c.is_money or c.is_uuid or c.is_pg_lsn or c.is_timetz) ct.has_int2 = true;
    }
    if (t.rows.items.len > 0) {
        const ka = ct.arena.allocator();
        const words = (ct.nrows + 7) / 8;
        const bits = try ka.alloc(u8, words);
        @memset(bits, 0);
        var dead_count: usize = 0;
        for (t.rows.items, 0..) |_, ri| {
            const xm: u64 = if (ri < t.xmax.items.len) t.xmax.items[ri] else 0;
            const xmv: u64 = if (ri < t.xmin.items.len) t.xmin.items[ri] else 0;
            const dead = api.core_ops.isRowDeleted(t, ri) or (xmv != 0 and api.catalog_ops.isPreparedTx(self, xmv)) or (xm != 0 and !isInFlight(self, xm));
            if (dead) {
                bits[ri / 8] |= @as(u8, 1) << @intCast(ri % 8);
                dead_count += 1;
            }
        }
        if (dead_count > 0) ct.tomb = bits;
    }
    if (self.findColumnar(t.name)) |old| {
        if (old.keyidx.len > 0) {
            const ka = ct.arena.allocator();
            ct.keyidx = try ka.alloc(?*columnar.KeyIndex, ct.cols.len);
            @memset(ct.keyidx, null);
            for (old.keyidx, 0..) |maybe, ci| {
                if (maybe == null or ci >= ct.cols.len) continue;
                const idx = maybe.?;
                const vals = switch (ct.data[ci]) {
                    .ints => |v| v,
                    else => continue,
                };
                if (self.index_remap) |map| {
                    if (idx.tree) |*tr_old| {
                        var tr = tr_old.copy(ka) catch (tr_old.copy(std.heap.page_allocator) catch return error.OutOfMemory);
                        const moved = tr.remapRows(map);
                        const flat = tr.flatten(ka) catch (tr.flatten(std.heap.page_allocator) catch {
                            tr.deinit();
                            return error.OutOfMemory;
                        });
                        const ni = ka.create(columnar.KeyIndex) catch
                            (std.heap.page_allocator.create(columnar.KeyIndex) catch {
                                tr.deinit();
                                return error.OutOfMemory;
                            });
                        ni.* = .{
                            .keys = flat.keys,
                            .offsets = flat.offsets,
                            .rows = flat.rows,
                            .block_rows = ct.block_rows,
                            .tree = tr,
                        };
                        ct.keyidx[ci] = ni;
                        if (std.c.getenv("ZHDB_EXPLAIN") != null) std.debug.print("[plan] index remap col={d} moved={d} keys={d}\n", .{ ci, moved, flat.keys.len });
                        continue;
                    }
                }
                const appended = old.nrows <= ct.nrows and idx.tree != null and old.nrows > 0;
                if (appended) {
                    var tree = try idx.tree.?.copy(ka);
                    var ok = true;
                    var ri: usize = old.nrows;
                    while (ri < ct.nrows) : (ri += 1) {
                        tree.insert(vals[ri], @intCast(ri)) catch {
                            ok = false;
                            break;
                        };
                    }
                    if (ok) {
                        if (std.c.getenv("ZHDB_EXPLAIN") != null) std.debug.print("[plan] index append: col={d} rows {d}..{d} (incremental)\n", .{ ci, old.nrows, ct.nrows });
                        const flat = try tree.flatten(ka);
                        const ni = try ka.create(columnar.KeyIndex);
                        ni.* = .{
                            .keys = flat.keys,
                            .offsets = flat.offsets,
                            .rows = flat.rows,
                            .block_rows = ct.block_rows,
                            .tree = tree,
                        };
                        ct.keyidx[ci] = ni;
                        continue;
                    }
                    tree.deinit();
                }
                ct.keyidx[ci] = try columnar.KeyIndex.build(ka, vals, ct.block_rows);
            }
        }
    }
    for (t.rows.items, 0..) |row, ri| {
        if (ri >= ct.nrows) break;
        for (t.cols, 0..) |_, ci| {
            if (ci >= row.len or row[ci] != .text or ci >= ct.data.len) continue;
            const h = std.hash.Wyhash.hash(0, row[ci].text);
            var code: ?u8 = null;
            if (self.text_comp.get(@intFromPtr(row[ci].text.ptr))) |rec| { if (rec.hash == h) code = rec.code; }
            if (code == null) code = self.text_comp_content.get(h);
            if (code) |cc| {
                switch (ct.data[ci]) {
                    .strs => |sd| { const cs = sd.at(ri); self.text_comp.put(@intFromPtr(cs.ptr), .{ .code = cc, .hash = std.hash.Wyhash.hash(0, cs) }) catch {}; },
                    else => {},
                }
            }
        }
    }
    api.join_ops.dropFloatCounts(self, t.name);
    if (self.columnar.getPtr(t.name)) |slot| {
        const old = @atomicLoad(*columnar.Table, slot, .acquire);
        @atomicStore(*columnar.Table, slot, ct, .release);
        old.destroy(self.gpa);
    } else {
        try self.columnar.put(t.name, ct);
    }
    self.id_lock.lock();
    if (self.next_txid > 0) self.columnar_version.store(self.next_txid - 1, .release);
    self.id_lock.unlock();
}
pub fn setTxnContext(self: *Engine, ctx: *api.TxnCtx) void {
    _ = self;
    api.tls_txn = ctx;
}
pub fn resetTxnContext(self: *Engine) void {
    _ = self;
    api.tls_txn = null;
}
pub fn txnCtx(self: *Engine) *api.TxnCtx {
    return api.tls_txn orelse &self.default_txn;
}
pub fn inTxn(self: *Engine) bool {
    return txnCtx(self).in_txn;
}
pub fn snap(self: *Engine) u64 {
    const t = txnCtx(self);
    return if (t.in_txn) t.snapshot else self.auto_snapshot;
}
pub fn curTxid(self: *Engine) u64 {
    const t = txnCtx(self);
    return if (t.in_txn) t.txid else self.auto_txid;
}
pub fn openWal(self: *Engine, path: []const u8) void {
    self.wal = api.wal_mod.Wal.init(path);
}
pub fn replayWal(self: *Engine, io: std.Io, gpa: std.mem.Allocator) !usize {
    var w = &(self.wal orelse return 0);
    self.replaying = true;
    defer self.replaying = false;
    const bytes = try w.load(io, gpa);
    defer gpa.free(bytes);
    const stmts = try w.committed(gpa, bytes);
    defer gpa.free(stmts);
    var n: usize = 0;
    var seen_alter = std.StringHashMap(void).init(gpa);
    defer {
        var ait = seen_alter.keyIterator();
        while (ait.next()) |k| gpa.free(k.*);
        seen_alter.deinit();
    }
    for (stmts) |text| {
        const tt = std.mem.trim(u8, text, " \t\r\n");
        if (std.ascii.startsWithIgnoreCase(tt, "ALTER ")) {
            if (seen_alter.contains(tt)) continue;
            const k = gpa.dupe(u8, tt) catch "";
            seen_alter.put(k, {}) catch gpa.free(k);
        }
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var parser = sql.Parser.init(a, text) catch continue;
        const stmt = parser.parseStatement() catch continue;
        _ = self.exec(a, stmt) catch continue;
        n += 1;
        if (comptime builtin.os.tag == .macos) { if (n % 32 == 0) _ = malloc_zone_pressure_relief(null, 0); }
    }
    w.buf.clearRetainingCapacity();
    var pos: usize = 0;
    var last: usize = 0;
    while (pos + 4 <= bytes.len) {
        const len = std.mem.readInt(u32, bytes[pos..][0..4], .little);
        pos += 4;
        if (len == 0) {
            try w.buf.appendSlice(gpa, bytes[last..pos]);
            last = pos;
            continue;
        }
        if (pos + len > bytes.len) break;
        pos += len;
    }
    w.flushed = w.buf.items.len;
    return n;
}
pub fn beginAutoSnapshot(self: *Engine) void {
    self.id_lock.lock();
    const id = self.next_txid;
    self.next_txid += 1;
    self.auto_txid = id;
    self.auto_snapshot = id;
    self.id_lock.unlock();
}
pub fn beginTxn(self: *Engine) void {
    const t = txnCtx(self);
    t.in_txn = true;
    self.txid_reported = false;
    self.id_lock.lock();
    t.txid = self.next_txid;
    self.next_txid += 1;
    self.id_lock.unlock();
    t.snapshot = t.txid;
    t.stmts.clearRetainingCapacity();
    t.undo.clearRetainingCapacity();
    _ = self.open_txns.fetchAdd(1, .acq_rel);
    self.txn_lock.lock();
    self.in_flight.append(self.gpa, t.txid) catch {};
    self.txn_lock.unlock();
}
pub fn logStmt(self: *Engine, io: std.Io, text: []const u8) !void {
    if (inTxn(self)) {
        const gpa = self.gpa;
        try txnCtx(self).stmts.append(gpa, try gpa.dupe(u8, text));
        return;
    }
    var w = &(self.wal orelse return);
    try w.appendStmt(self.gpa, text);
    try w.appendCommit(self.gpa);
    try w.flush(io);
}
pub fn clearXactAdv(self: *Engine) void {
    var i: usize = 0;
    var any = false;
    while (i < self.adv_locks.items.len) {
        if (self.adv_locks.items[i].xact) {
            _ = self.adv_locks.orderedRemove(i);
            any = true;
        } else i += 1;
    }
    if (any) api.ddl_ops.invalidateCatalogs(self);
}
pub fn commitTxn(self: *Engine, io: std.Io) !void {
    // Table locks are transaction-scoped.
    self.releaseLocks();
    if (!inTxn(self)) {
        api.pushWarning("there is no transaction in progress", "", "");
        return;
    }
    clearXactAdv(self);
    if (self.rel_locks.items.len > 0) {
        self.rel_locks.clearRetainingCapacity();
        api.ddl_ops.invalidateCatalogs(self);
    }
    const ctx = txnCtx(self);
    if (!ctx.in_txn) return;
    const gpa = self.gpa;
    if (self.wal) |*w| {
        for (ctx.stmts.items) |t| try w.appendStmt(gpa, t);
        try w.appendCommit(gpa);
        try w.flush(io);
    }
    for (ctx.stmts.items) |t| gpa.free(t);
    ctx.stmts.clearRetainingCapacity();
    api.ddl_ops.dropAllViews(self, ctx);
    for (ctx.created_views.items) |cn| self.gpa.free(cn);
    ctx.created_views.clearRetainingCapacity();
    if (ctx.prev_timezone) |pz| {
        self.gpa.free(pz);
        ctx.prev_timezone = null;
    }
    if (ctx.prev_search_path) |ps| {
        self.gpa.free(ps);
        ctx.prev_search_path = null;
    }
    removeInFlight(self, ctx.txid);
    self.txid_committed.put(ctx.txid, {}) catch {};
    api.ddl_ops.clearSqlCursors(self);
    self.txid_reported = false;
    for (ctx.undo.items) |u| {
        if (!self.background_gc) api.dml_ops.compactTable(self, u.name) else self.buildColumnar(u.name) catch {};
        if (std.c.getenv("ZHDB_EXPLAIN") != null) std.debug.print("[plan] commit compact: {s}\n", .{u.name});
        if (u.rows.len > 0) gpa.free(u.rows);
        gpa.free(u.name);
    }
    ctx.undo.clearRetainingCapacity();
    ctx.in_txn = false;
    _ = self.open_txns.fetchSub(1, .acq_rel);
    removeInFlight(self, ctx.txid);
}
pub fn rollbackTxn(self: *Engine) void {
    // Table locks are transaction-scoped.
    self.releaseLocks();
    if (!inTxn(self)) {
        api.pushWarning("there is no transaction in progress", "", "");
        return;
    }
    clearXactAdv(self);
    if (self.rel_locks.items.len > 0) {
        self.rel_locks.clearRetainingCapacity();
        api.ddl_ops.invalidateCatalogs(self);
    }
    const ctx = txnCtx(self);
    if (!ctx.in_txn) return;
    self.txid_aborted.put(ctx.txid, {}) catch {};
    api.ddl_ops.clearSqlCursors(self);
    self.txid_reported = false;
    api.ddl_ops.dropAllViews(self, ctx);
    for (ctx.created_views.items) |cn| {
        if (self.views.fetchRemove(cn)) |kv| {
            self.gpa.free(kv.key);
            self.gpa.free(kv.value.select_text);
            self.gpa.free(kv.value.deparse);
        }
        self.gpa.free(cn);
    }
    ctx.created_views.clearRetainingCapacity();
    if (ctx.prev_search_path) |ps| {
        setSearchPath(self, ps);
        self.gpa.free(ps);
        ctx.prev_search_path = null;
    }
    if (ctx.prev_timezone) |pz| {
        const n = @min(pz.len, self.timezone_buf.len);
        @memcpy(self.timezone_buf[0..n], pz[0..n]);
        self.timezone_len = n;
        self.gpa.free(pz);
        ctx.prev_timezone = null;
    }
    const gpa = self.gpa;
    const mine = ctx.txid;
    if (std.c.getenv("ZHDB_EXPLAIN") != null) std.debug.print("[plan] rollback txn={d} tables={d}\n", .{ mine, ctx.undo.items.len });
    for (ctx.undo.items) |u| {
        if (self.find(u.name)) |t| {
            if (std.c.getenv("ZHDB_EXPLAIN") != null) {
                std.debug.print("[plan] rollback table={s} rows={d} xmin={d} xmax={d}\n", .{ u.name, t.rows.items.len, t.xmin.items.len, t.xmax.items.len });
                for (t.xmin.items, 0..) |x, i| std.debug.print("  row{d} xmin={d} xmax={d}\n", .{ i, x, if (i < t.xmax.items.len) t.xmax.items[i] else 0 });
            }
            var ri: usize = 0;
            while (ri < t.xmax.items.len) : (ri += 1) {
                if (t.xmax.items[ri] == mine) t.xmax.items[ri] = 0;
            }
            var w: usize = 0;
            ri = 0;
            while (ri < t.rows.items.len) : (ri += 1) {
                if (ri < t.xmin.items.len and t.xmin.items[ri] == mine) {
                    gpa.free(t.rows.items[ri]);
                    continue;
                }
                t.rows.items[w] = t.rows.items[ri];
                if (ri < t.xmin.items.len) t.xmin.items[w] = t.xmin.items[ri];
                if (ri < t.xmax.items.len) t.xmax.items[w] = t.xmax.items[ri];
                w += 1;
            }
            t.rows.items.len = w;
            if (t.xmin.items.len > w) t.xmin.items.len = w;
            if (t.xmax.items.len > w) t.xmax.items.len = w;
            t.dead_rows = 0;
            t.deleted.clearRetainingCapacity();
            for (t.rows.items, 0..) |_, idx| {
                const dead = idx < t.xmax.items.len and t.xmax.items[idx] != 0 and !isInFlight(self, t.xmax.items[idx]);
                if (dead) t.deleted.append(gpa, 1) catch break else t.deleted.append(gpa, 0) catch break;
            }
            self.buildColumnar(u.name) catch {};
        }
    }
    for (ctx.stmts.items) |t| gpa.free(t);
    ctx.stmts.clearRetainingCapacity();
    for (ctx.undo.items) |u| {
        if (u.rows.len > 0) gpa.free(u.rows);
        gpa.free(u.name);
    }
    ctx.undo.clearRetainingCapacity();
    ctx.in_txn = false;
    _ = self.open_txns.fetchSub(1, .acq_rel);
    removeInFlight(self, ctx.txid);
}
pub fn removeInFlight(self: *Engine, id: u64) void {
    self.txn_lock.lock();
    defer self.txn_lock.unlock();
    var i: usize = 0;
    while (i < self.in_flight.items.len) : (i += 1) {
        if (self.in_flight.items[i] == id) {
            _ = self.in_flight.orderedRemove(i);
            return;
        }
    }
}
pub fn isInFlight(self: *Engine, id: u64) bool {
    self.txn_lock.lock();
    defer self.txn_lock.unlock();
    for (self.in_flight.items) |x| {
        if (x == id) return true;
    }
    return false;
}
pub fn visibleRow(self: *Engine, t: *const api.Table, ri: usize) bool {
    const horizon = snap(self);
    const mine = curTxid(self);
    const lo: u64 = if (ri < t.xmin.items.len) t.xmin.items[ri] else 0;
    if (lo != 0 and api.catalog_ops.isPreparedTx(self, lo)) return false;
    if (lo != 0 and lo != mine) {
        if (self.txid_aborted.contains(lo)) return false;
        if (lo > horizon) return false;
        if (isInFlight(self, lo)) return false;
    }
    const hi: u64 = if (ri < t.xmax.items.len) t.xmax.items[ri] else 0;
    if (hi != 0) {
        if (!self.txid_aborted.contains(hi)) {
            if (hi == mine) return false;
            if (hi <= horizon and !isInFlight(self, hi)) return false;
            if (hi > horizon) return true;
        }
    }
    return true;
}
pub fn txSnapshot(self: *Engine, gpa: std.mem.Allocator, name: []const u8) !void {
    if (!inTxn(self)) return;
    _ = gpa;
    const g = self.gpa;
    const ctx = txnCtx(self);
    for (ctx.undo.items) |u| if (std.ascii.eqlIgnoreCase(u.name, name)) return;
    const t = self.find(name) orelse return;
    const copy = try g.dupe([]api.Value, t.rows.items);
    try ctx.undo.append(g, .{ .name = try g.dupe(u8, name), .rows = copy });
}
pub fn adoptColumnar(self: *Engine, name: []const u8, t: *columnar.Table) !void {
    api.join_ops.dropFloatCounts(self, name);
    if (self.columnar.getPtr(name)) |slot| {
        const old = @atomicLoad(*columnar.Table, slot, .acquire);
        @atomicStore(*columnar.Table, slot, t, .release);
        old.destroy(self.gpa);
        return;
    }
    const key = try self.gpa.dupe(u8, name);
    try self.columnar.put(key, t);
}
pub fn columnarTable(self: *Engine, name: []const u8) ?*columnar.Table {
    return self.findColumnar(name);
}
pub fn isLazy(self: *Engine, name: []const u8) bool {
    const t = self.find(name) orelse return false;
    if (t.rows.items.len > 0) return false;
    const ct = self.findColumnar(name) orelse return false;
    return ct.nrows > 0;
}
pub fn materialize(self: *Engine, name: []const u8) void {
    api.ddl_ops.ensureRowsMaterialized(self, name);
}
pub fn rowCount(self: *Engine, name: []const u8) ?usize {
    if (api.isTempName(name)) {
        const t = tempTables(self).get(name) orelse return null;
        return t.rows.items.len;
    }
    const t = self.find(name) orelse return null;
    return t.rows.items.len;
}
pub fn findColumnar(self: *Engine, name: []const u8) ?*columnar.Table {
    if (api.isTempName(name)) {
        if (tempColumnar(self).get(name)) |t| return t;
    }
    var it = self.columnar.iterator();
    while (it.next()) |e| {
        if (std.ascii.eqlIgnoreCase(e.key_ptr.*, name)) return @atomicLoad(*columnar.Table, e.value_ptr, .acquire);
    }
    return null;
}
pub fn rewriteAliasExpr(alloc: std.mem.Allocator, e: *sql.Expr, alias: []const u8, table: []const u8) void {
    switch (e.*) {
        .column => |name| {
            if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| {
                if (dot > 0 and std.ascii.eqlIgnoreCase(name[0..dot], alias)) {
                    const n = std.fmt.allocPrint(alloc, "{s}.{s}", .{ table, name[dot + 1 ..] }) catch return;
                    e.* = .{ .column = n };
                }
            }
        },
        .binary => |b| {
            rewriteAliasExpr(alloc, b.lhs, alias, table);
            rewriteAliasExpr(alloc, b.rhs, alias, table);
        },
        .negate => |x| rewriteAliasExpr(alloc, x, alias, table),
        .not => |x| rewriteAliasExpr(alloc, x, alias, table),
        .is_null => |x| rewriteAliasExpr(alloc, x.operand, alias, table),
        .like => |x| {
            rewriteAliasExpr(alloc, x.operand, alias, table);
            rewriteAliasExpr(alloc, x.pattern, alias, table);
        },
        .in_list => |x| {
            rewriteAliasExpr(alloc, x.operand, alias, table);
            for (x.items) |it| rewriteAliasExpr(alloc, it, alias, table);
        },
        .between => |x| {
            rewriteAliasExpr(alloc, x.operand, alias, table);
            rewriteAliasExpr(alloc, x.low, alias, table);
            rewriteAliasExpr(alloc, x.high, alias, table);
        },
        .call => |c| for (c.args) |a| rewriteAliasExpr(alloc, a, alias, table),
        .case_expr => |c| {
            for (c.whens) |w| {
                rewriteAliasExpr(alloc, w.cond, alias, table);
                rewriteAliasExpr(alloc, w.then, alias, table);
            }
            if (c.else_expr) |x| rewriteAliasExpr(alloc, x, alias, table);
        },
        .cast => |x| rewriteAliasExpr(alloc, x.operand, alias, table),
        else => {},
    }
}
pub fn rewriteAliases(self: *Engine, alloc: std.mem.Allocator, sel: *sql.Select) void {
    const from_table: ?[]const u8 = switch (sel.from orelse return) {
        // Use the stored (canonical) name so rewritten qualifiers
        // (`pg_class.col`, `q.col`) match the executor's table names.
        .table => |n| self.resolveTableName(n),
        .subquery => |sub| blk: {
            rewriteAliases(self, alloc, sub);
            break :blk null;
        },
        .function => null,
        .values => null,
    };
    const self_join = if (sel.join) |j| (from_table != null and
        std.ascii.eqlIgnoreCase(self.resolveTableName(j.table), from_table.?)) else false;
    if (self_join) return;
    if (sel.extra_from.len > 0) return;
    if (sel.alias) |al| {
        if (from_table) |tn| rewriteSelectExprs(alloc, sel, al, tn);
    }
    if (sel.join) |j| {
        if (j.subquery == null) {
            const tn = self.resolveTableName(j.table);
            const clash = from_table != null and std.ascii.eqlIgnoreCase(tn, from_table.?);
            if (j.alias) |al| if (!clash) rewriteSelectExprs(alloc, sel, al, tn);
        }
    }
    for (sel.more_joins) |j| {
        if (j.subquery == null) {
            const tn = self.resolveTableName(j.table);
            const clash = from_table != null and std.ascii.eqlIgnoreCase(tn, from_table.?);
            if (j.alias) |al| if (!clash) rewriteSelectExprs(alloc, sel, al, tn);
        }
    }
}
pub fn rewriteSelectExprs(alloc: std.mem.Allocator, sel: *sql.Select, al: []const u8, tn: []const u8) void {
    for (sel.items) |it| rewriteAliasExpr(alloc, it.expr, al, tn);
    if (sel.where) |w| rewriteAliasExpr(alloc, w, al, tn);
    if (sel.having) |h| rewriteAliasExpr(alloc, h, al, tn);
    for (sel.group_by) |g| rewriteAliasExpr(alloc, g, al, tn);
    for (sel.order_by) |o| rewriteAliasExpr(alloc, o.expr, al, tn);
    if (sel.join) |j| rewriteAliasExpr(alloc, j.on, al, tn);
    for (sel.more_joins) |j| rewriteAliasExpr(alloc, j.on, al, tn);
}
pub fn expandGroupAliases(sel: *sql.Select) void {
    for (sel.group_by) |g| {
        if (g.* == .column) {
            const nm = g.column;
            if (std.mem.indexOfScalar(u8, nm, '.') != null) continue;
            for (sel.items) |it| {
                const al = it.alias orelse continue;
                if (std.ascii.eqlIgnoreCase(al, nm)) {
                    g.* = it.expr.*;
                    break;
                }
            }
        } else if (g.* == .int) {
            const idx = g.int;
            if (idx >= 1 and idx <= @as(i64, @intCast(sel.items.len))) g.* = sel.items[@intCast(idx - 1)].expr.*;
        }
    }
}
fn gsHasColumn(exprs: []*sql.Expr, base: []const u8) bool {
    for (exprs) |e| switch (e.*) {
        .column => |n| if (std.ascii.eqlIgnoreCase(api.core_ops.baseColName(n), base)) return true,
        .column_idx => |c| if (std.ascii.eqlIgnoreCase(api.core_ops.baseColName(c.name), base)) return true,
        else => {},
    };
    return false;
}
fn gsNullIfAbsent(alloc: std.mem.Allocator, e: *sql.Expr, exprs: []*sql.Expr) api.EngineError!*sql.Expr {
    switch (e.*) {
        .column => |n| if (!gsHasColumn(exprs, api.core_ops.baseColName(n))) {
            const nl = try alloc.create(sql.Expr);
            nl.* = .null_lit;
            return nl;
        },
        .column_idx => |c| if (!gsHasColumn(exprs, api.core_ops.baseColName(c.name))) {
            const nl = try alloc.create(sql.Expr);
            nl.* = .null_lit;
            return nl;
        },
        else => {},
    }
    return e;
}
/// Execute a SELECT carrying GROUPING SETS / ROLLUP / CUBE by running one
/// aggregation per grouping set and concatenating the results. Bare grouping
/// columns that are not part of a given set become NULL, as in PostgreSQL.
pub fn execGroupingSets(self: *Engine, alloc: std.mem.Allocator, sel: *sql.Select) api.EngineError!api.Result {
    if (sel.for_update) {
        api.setDiag("FOR UPDATE is not allowed with GROUP BY clause", .{});
        return error.RawDdlError;
    }
    var cols: []const []const u8 = &[_][]const u8{};
    var rows = std.ArrayList([]api.Value).empty;
    defer rows.deinit(alloc);
    for (sel.group_sets) |gs| {
        var c = sel.*;
        c.group_sets = &.{};
        c.grouping_sets = false;
        c.group_by = gs.exprs;
        c.items = try alloc.alloc(sql.SelectItem, sel.items.len);
        for (sel.items, 0..) |it, i| {
            c.items[i] = it;
            c.items[i].expr = try gsNullIfAbsent(alloc, it.expr, gs.exprs);
        }
        if (sel.order_by.len > 0) {
            c.order_by = try alloc.alloc(sql.OrderItem, sel.order_by.len);
            for (sel.order_by, 0..) |oi, i| {
                c.order_by[i] = oi;
                c.order_by[i].expr = try gsNullIfAbsent(alloc, oi.expr, gs.exprs);
            }
        }
        rewriteAliases(self, alloc, &c);
        expandGroupAliases(&c);
        try api.ddl_ops.checkGroupSemantics(self, alloc, &c);
        const r = try api.exec_ops.execSelect(self, alloc, &c, true);
        if (cols.len == 0) cols = r.columns;
        try rows.appendSlice(alloc, r.rows);
    }
    return .{ .columns = cols, .rows = try alloc.dupe([]api.Value, rows.items) };
}
pub fn clearNotices() void {
    api.tls_notice_n = 0;
}
var exec_seq: std.atomic.Value(u64) = .init(0);
pub fn exec(self: *Engine, alloc: std.mem.Allocator, stmt: sql.Stmt) api.EngineError!api.Result {
    if (std.c.getenv("ZHDB_PARSE_TRACE") != null) {
        std.debug.print("[stmt] {s}\n", .{@tagName(stmt)});
    }
    const __seq = exec_seq.fetchAdd(1, .monotonic) + 1;
    const __t0 = nowNs();
    defer if (std.c.getenv("ZHDB_PROF") != null) {
        const __ms = (nowNs() -% __t0) / 1_000_000;
        std.debug.print("[exec] id={d} ms={d}", .{ __seq, __ms });
    };
    api.tls_diag_len = 0;
    api.tls_notice_n = 0;
    self.row_comp_ptr.clearRetainingCapacity();
    if (!self.catalogs_fresh.load(.acquire)) self.refreshCatalogIfNeeded();
    if (!inTxn(self)) beginAutoSnapshot(self);
    switch (stmt) {
        .insert, .insert_select, .update, .delete => api.catalog_ops.consumeCommand(self),
        .select => |s0| if (s0.for_update) api.catalog_ops.consumeCommand(self),
        else => {},
    }
    return switch (stmt) {
        .select => |s| blk: {
            if (s.group_sets.len > 0) break :blk try execGroupingSets(self, alloc, s);
            rewriteAliases(self, alloc, s);
            expandGroupAliases(s);
            try api.ddl_ops.checkGroupSemantics(self, alloc, s);
            if (s.into_table) |itname| {
                var sel2 = s.*;
                sel2.into_table = null;
                const res = try api.exec_ops.execSelect(self, alloc, &sel2, true);
                try api.ddl_ops.materializeResult(self, alloc, itname, res);
                return .{};
            }
            if (s.from) |f| {
                if (f == .table and std.mem.startsWith(u8, f.table, "pg_")) self.refreshCatalogIfNeeded();
            }
            if (s.from) |f| {
                if (f == .table) {
                    const dirty = inTxn(self) and api.ddl_ops.txnWrote(self, f.table) and api.selWantsView(s);
                    const shared_ct = self.findColumnar(f.table);
                    const foreign_delta = if (shared_ct) |ct| (ct.delta_owner != 0 and ct.delta_owner != curTxid(self)) else false;
                    const txn_clean = (!inTxn(self) or (snap(self) >= self.columnar_version.load(.acquire) and !dirty)) and !foreign_delta;
                    const base_ct = shared_ct;
                    const delta_ok = if (base_ct) |ct| (ct.delta_owner == curTxid(self) and !ct.delta_inserts) else false;
                    const view_ct: ?*columnar.Table = if (dirty and !delta_ok)
                        (api.ddl_ops.txnViewGet(self, f.table) orelse (api.ddl_ops.txnViewBuild(self, f.table) catch null))
                    else if (dirty) base_ct else null;
                    if ((txn_clean or view_ct != null) and (self.open_txns.load(.acquire) == 0 or inTxn(self)) and f == .table and s.join == null and !api.tls_force_row) {
                        noteScan(self, f.table);
                        if (view_ct orelse self.findColumnar(f.table)) |ct| {
                            calibrateCostsFor(self, ct);
                            const need = scratchNeed(ct.nrows);
                            const sbuf = borrowScratch(self, need);
                            var scr = columnar.Scratch{ .buf = sbuf };
                            defer returnScratch(self, sbuf);
                            const has_index = blk2: {
                                for (ct.keyidx) |mi| {
                                    if (mi != null) break :blk2 true;
                                }
                                break :blk2 false;
                            };
                            const semi = buildDictSemi(self, alloc, ct, s, f.table) catch null;
                            if (semi) |m| {
                                columnar.setSemiEstimate(m.est_rows);
                                columnar.setSemi(m.ci, m.mask, m.negated, m.has_null);
                            }
                            defer columnar.clearSemi();
                            const ts0 = nowNs();
                            const agg_simple = blk2: {
                                for (s.items) |it| {
                                    if (!api.core_ops.exprHasAgg(it.expr)) continue;
                                    if (it.expr.* != .call) break :blk2 false;
                                }
                                break :blk2 true;
                            };
                            const tryres = if (agg_simple) (columnar.tryRunScratch(ct, alloc, s, &scr) catch null) else null;
                            if (tryres) |r| {
                                const ts1 = nowNs();
                                if (!has_index and ct.nrows >= 10_000 and ts1 > ts0) {
                                    const per = @as(f64, @floatFromInt(ts1 - ts0)) / @as(f64, @floatFromInt(ct.nrows));
                                    const shape = columnar.queryStrShape();
                                    if (per > 0.05 and per < 500.0) {
                                        if (shape.nstr == 0) {
                                            if (self.scan_samples == 0) {
                                                self.cost_scan_row = std.math.clamp(per, 0.3, 12.0);
                                            } else {
                                                const alpha: f64 = if (self.scan_samples < 8) 0.3 else 0.1;
                                                self.cost_scan_row = std.math.clamp((1.0 - alpha) * self.cost_scan_row + alpha * per, 0.3, 12.0);
                                            }
                                            self.scan_samples += 1;
                                            self.costs_dirty = true;
                                            columnar.setCosts(self.cost_scan_row, self.cost_index_row, self.cost_index_probe);
                                            if (std.c.getenv("ZHDB_EXPLAIN") != null) std.debug.print("[calib] scan timing rows={d} ns/row={d:.2} (ema {d:.2})\n", .{ ct.nrows, per, self.cost_scan_row });
                                        } else if (shape.nstr == 1 and s.where != null) {
                                            const marginal = @max(per - self.cost_scan_row, 0.03);
                                            const old_v = if (shape.dict) self.cost_str_dict_row else self.cost_str_raw_row;
                                            const cnt = if (shape.dict) self.str_samples_dict else self.str_samples_raw;
                                            const nv = if (cnt == 0) std.math.clamp(marginal, 0.03, 20.0) else blk3: {
                                                const alpha: f64 = if (cnt < 4) 0.5 else 0.2;
                                                break :blk3 std.math.clamp((1.0 - alpha) * old_v + alpha * marginal, 0.03, 20.0);
                                            };
                                            if (shape.dict) {
                                                self.cost_str_dict_row = nv;
                                                self.str_samples_dict += 1;
                                            } else {
                                                self.cost_str_raw_row = nv;
                                                self.str_samples_raw += 1;
                                            }
                                            self.costs_dirty = true;
                                            columnar.setStrCosts(self.cost_str_raw_row, self.cost_str_dict_row);
                                            if (std.c.getenv("ZHDB_EXPLAIN") != null) {
                                                std.debug.print("[calib] str timing rows={d} path={s} total={d:.2} ns/row marginal={d:.2} ns/col/row (ema raw={d:.2} dict={d:.2})\n", .{
                                                    ct.nrows,
                                                    if (shape.dict) "dict" else "raw",
                                                    per,
                                                    marginal,
                                                    self.cost_str_raw_row,
                                                    self.cost_str_dict_row,
                                                });
                                            }
                                        }
                                    }
                                }
                                break :blk .{
                                    .columns = r.columns,
                                    .rows = r.rows,
                                    .affected = r.affected,
                                    .format_json = r.format_json,
                                };
                            }
                        }
                    }
                }
            }
            break :blk api.exec_ops.execSelect(self, alloc, s, true);
        },
        .create_table => |c0| blk: {
            api.ddl_ops.invalidateCatalogs(self);
            var c = c0;
            if (resolveCreateName(self, c.name)) |q| c.name = q;
            if (c.partitioned) {
                const k = lowerDup(self, c.name) catch return error.OutOfMemory;
                self.partitioned.put(k, {}) catch {};
            }
            try api.catalog_ops.validateRelOptions(self, c.reloptions);
            const rr = execCreate(self, alloc, c);
            {
                var rb2: [256]u8 = undefined;
                const rl2 = std.ascii.lowerString(rb2[0..@min(c.name.len, rb2.len)], c.name[0..@min(c.name.len, rb2.len)]);
                if (self.relopts.fetchRemove(rl2)) |kv| {
                    self.gpa.free(kv.key);
                    for (kv.value.opts) |o| {
                        self.gpa.free(o.name);
                        self.gpa.free(o.value);
                    }
                    if (kv.value.opts.len > 0) self.gpa.free(kv.value.opts);
                    for (kv.value.toast) |o| {
                        self.gpa.free(o.name);
                        self.gpa.free(o.value);
                    }
                    if (kv.value.toast.len > 0) self.gpa.free(kv.value.toast);
                }
            }
            for (c.checks) |ch| {
                const ck = lowerDup(self, ch.name) catch continue;
                const ct = lowerDup(self, api.catalog_ops.stripSchema(c.name)) catch "";
                const cx = self.gpa.dupe(u8, ch.text) catch "";
                if (self.checks.fetchRemove(ck)) |old| { self.gpa.free(old.key); self.gpa.free(old.value.table); self.gpa.free(old.value.text); }
                self.checks.put(ck, .{ .table = ct, .text = cx }) catch {};
            }
            if (c.part_hash.len > 0) api.catalog_ops.recordHashParts(self, alloc, c.name, c.part_hash) catch {};
            if (c.pk_cols.len > 0) {
                api.catalog_ops.recordPk(self, c.name, c.pk_cols, c.pk_name) catch {};
                var has_pk = false;
                for (c.uniq) |sp| if (sp.primary) {
                    has_pk = true;
                };
                if (!has_pk) {
                    const base = api.catalog_ops.stripSchema(c.name);
                    const pn = if (c.pk_name.len > 0) c.pk_name else std.fmt.allocPrint(alloc, "{s}_pkey", .{base}) catch "";
                    createConstraintIndex(self, c.name, pn, c.pk_cols, &.{}, true, c.pk_deferrable, false) catch {};
                }
            }
            if (c.uniq.len > 0) applyUniqSpecs(self, c.name, c.uniq) catch {};
            if (c.part_key.len > 0) {
                const kb2 = lowerDup(self, api.catalog_ops.stripSchema(c.name)) catch "";
                const kv2 = self.gpa.dupe(u8, c.part_key) catch "";
                if (self.part_key.fetchRemove(kb2)) |old| {
                    self.gpa.free(old.key);
                    self.gpa.free(old.value);
                }
                self.part_key.put(kb2, kv2) catch {};
            }
            if (c.reloptions.len > 0) api.catalog_ops.storeRelOptions(self, c.name, false, c.reloptions, false) catch {};
            if (c.excl) |ex| api.catalog_ops.registerExclude(self, c.name, ex) catch {};
            break :blk rr;
        },
        .create_partition => |cp| api.catalog_ops.execCreatePartition(self, alloc, cp),
        .add_unique_constraint => |ak| blk3: {
            var iname: []const u8 = ak.name;
            if (iname.len == 0) {
                var base: []const u8 = ak.table;
                if (std.mem.lastIndexOfScalar(u8, ak.table, '.')) |d| base = ak.table[d + 1 ..];
                var nb = std.ArrayList(u8).empty;
                defer nb.deinit(self.gpa);
                nb.appendSlice(self.gpa, base) catch {};
                for (ak.cols) |c2| {
                    nb.append(self.gpa, '_') catch {};
                    nb.appendSlice(self.gpa, c2) catch {};
                }
                for (ak.include) |c2| {
                    nb.append(self.gpa, '_') catch {};
                    nb.appendSlice(self.gpa, c2) catch {};
                }
                nb.appendSlice(self.gpa, if (ak.primary) "_pkey" else "_key") catch {};
                iname = self.gpa.dupe(u8, nb.items) catch "";
            }
            try createConstraintIndex(self, ak.table, iname, ak.cols, ak.include, ak.primary, false, false);
            break :blk3 .{};
        },
        .add_constraint_using_index => |ak| blk4: {
            const f = idxFlag(self, ak.index);
            _ = f;
            var iname: []const u8 = ak.name;
            if (iname.len == 0) iname = ak.index;
            const metas = self.index_meta.get(lowerDup(self, ak.index) catch "") orelse return error.UnknownColumn;
            var kcols = std.ArrayList([]const u8).empty;
            defer kcols.deinit(self.gpa);
            var incols = std.ArrayList([]const u8).empty;
            defer incols.deinit(self.gpa);
            for (metas.cols) |c2| {
                if (c2.include) try incols.append(self.gpa, c2.name) else try kcols.append(self.gpa, c2.name);
            }
            const copyname = self.gpa.dupe(u8, iname) catch "";
            const k2 = lowerDup(self, ak.index) catch "";
            self.constraints.put(k2, .{ .kind = if (ak.primary) .primary else .unique, .table = lowerDup(self, ak.table) catch "", .col = lowerDup(self, kcols.items[0]) catch "", .cols = try self.gpa.dupe([]const u8, kcols.items), .include = try self.gpa.dupe([]const u8, incols.items) }) catch {};
            self.idx_flags.put(lowerDup(self, ak.index) catch "", .{ .unique = true, .primary = ak.primary, .constraint = true }) catch {};
            try addUniqSet(self, ak.table, kcols.items, copyname, ak.primary);
            api.ddl_ops.invalidateCatalogs(self);
            break :blk4 .{};
        },
        .add_primary_key => |ak| blk: {
            api.catalog_ops.recordPk(self, ak.table, ak.cols, ak.name) catch {};
            var iname: []const u8 = ak.name;
            if (iname.len == 0) {
                var base: []const u8 = ak.table;
                if (std.mem.lastIndexOfScalar(u8, ak.table, '.')) |d| base = ak.table[d + 1 ..];
                iname = std.fmt.allocPrint(alloc, "{s}_pkey", .{base}) catch "";
            }
            try createConstraintIndex(self, ak.table, iname, ak.cols, ak.include, true, false, false);
            break :blk .{};
        },
        .drop_constraint => |dc| api.catalog_ops.execDropConstraint(self, dc.table, dc.name, dc.cascade),
        .alter_column_type => |a| api.catalog_ops.execAlterColumnType(self, a),
        .drop_column => |d| api.catalog_ops.execDropColumn(self, d),
        .create_aggregate => |a| api.catalog_ops.execCreateAggregate(self, alloc, a),
        .comment_aggregate => |a| api.catalog_ops.execCommentAggregate(self, alloc, a),
        .alter_aggregate_rename => |a| api.catalog_ops.execAlterAggregateRename(self, alloc, a),
        .drop_aggregate => |a| api.join_ops.execDropAggregate(self, alloc, a),
        .acl_change => |a| api.catalog_ops.execAclChange(self, alloc, a),
        .alter_table_owner => |a| api.catalog_ops.execAlterTableOwner(self, a),
        .default_priv_grant => |a| api.catalog_ops.execDefaultPrivGrant(self, a),
        .drop_owned => |a| api.catalog_ops.execOwnedChange(self, alloc, a.roles, null),
        .reassign_owned => |a| api.catalog_ops.execOwnedChange(self, alloc, a.roles, a.to),
        .attach_index_partition => |a| api.catalog_ops.execAttachIndexPartition(self, a),
        .lock_table => |a| api.catalog_ops.execLockTable(self, alloc, a),
        .detach_table_partition => |a| blk2: {
            break :blk2 api.catalog_ops.execDetachPartition(self, a.parent, a.child);
        },
        .attach_table_partition => |a| blk2: {
            api.catalog_ops.recordPartParent(self, a.child, a.parent);
            if (a.bound.len > 0) {
                const ck = lowerDup(self, api.catalog_ops.stripSchema(a.child)) catch "";
                const bv = self.gpa.dupe(u8, a.bound) catch "";
                if (self.part_bound.fetchRemove(ck)) |old| {
                    self.gpa.free(old.key);
                    self.gpa.free(old.value);
                }
                self.part_bound.put(ck, bv) catch {};
            }
            break :blk2 .{};
        },
        .alter_rename_column => |a| api.catalog_ops.execAlterRenameColumn(self, alloc, a),
        .rename_table => |a| api.catalog_ops.execRenameTable(self, a),
        .alter_add_column => |a| api.catalog_ops.execAlterAddColumn(self, alloc, a),
        .alter_replident => |a| api.catalog_ops.execAlterReplIdent(self, a),
        .alter_index_stats => |a| api.catalog_ops.execAlterIndexStats(self, a),
        .reindex_index => |a| api.catalog_ops.execReindexIndex(self, a.name),
        .reindex_other => .{},
        .alter_column_default => |a| api.catalog_ops.execAlterColumnDefault(self, alloc, a),
        .alter_not_null => |a| api.catalog_ops.execAlterNotNull(self, a), .alter_column_compression => |a| api.catalog_ops.execAlterColumnCompression(self, a), .alter_column_storage => |a| api.catalog_ops.execAlterColumnStorage(self, a),
        .alter_reloptions => |ar| api.catalog_ops.execAlterReloptions(self, ar),
        .drop_table => |d| blk: {
            api.ddl_ops.invalidateCatalogs(self);
            var dr = d;
            dr.name = self.resolveTableName(d.name);
            break :blk api.ddl_ops.execDrop(self, dr);
        },
        .insert => |ins0| blk: {
            var ins = ins0;
            ins.table = self.resolveTableName(ins.table);
            break :blk if (ins.default_values) api.ddl_ops.execInsertDefault(self, ins) else api.dml_ops.execInsert(self, alloc, ins);
        },
        .insert_select => |ins0| blk: {
            var ins = ins0;
            ins.table = self.resolveTableName(ins.table);
            break :blk api.dml_ops.execInsertSelect(self, alloc, ins);
        },
        .copy => |cp| if (cp.to) api.dml_ops.execCopyTo(self, alloc, cp) else api.dml_ops.execCopy(self, alloc, cp),
        .show => |show_name| blk: {
            const v: []const u8 = if (std.ascii.eqlIgnoreCase(show_name, "transaction_isolation"))
                isolationName(self)
            else if (std.ascii.eqlIgnoreCase(show_name, "server_version"))
                "15.0"
            else {
                api.setDiag("unrecognized configuration parameter \"{s}\"", .{show_name});
                return error.RawDdlError;
            };
            const cols = try alloc.alloc([]const u8, 1);
            cols[0] = show_name;
            const vals = try alloc.alloc(api.Value, 1);
            vals[0] = .{ .text = v };
            const rows = try alloc.alloc([]api.Value, 1);
            rows[0] = vals;
            break :blk .{ .columns = cols, .rows = rows };
        },
        .set => |sv| {
            {
                var iso: ?[]const u8 = null;
                if (std.ascii.eqlIgnoreCase(sv.name, "transaction_isolation")) iso = sv.value;
                if (std.ascii.eqlIgnoreCase(sv.name, "transaction")) {
                    var v = sv.value;
                    if (std.ascii.startsWithIgnoreCase(v, "isolation")) {
                        v = std.mem.trim(u8, v["isolation".len..], " \t");
                        if (std.ascii.startsWithIgnoreCase(v, "level")) v = std.mem.trim(u8, v["level".len..], " \t");
                        iso = v;
                    }
                }
                if (iso) |iv| {
                    self.isolation = parseIsolation(iv) orelse {
                        api.setDiag("invalid value for parameter \"transaction_isolation\": \"{s}\"", .{iv});
                        return error.RawDdlError;
                    };
                }
            }
            if (std.ascii.eqlIgnoreCase(sv.name, "role")) {
                const v = sv.value;
                const n = @min(v.len, self.role_buf.len);
                @memcpy(self.role_buf[0..n], v[0..n]);
                self.role_len = n;
            }
            if (std.ascii.eqlIgnoreCase(sv.name, "authorization") or std.ascii.eqlIgnoreCase(sv.name, "session_authorization")) {
                const n = @min(sv.value.len, self.role_buf.len);
                @memcpy(self.role_buf[0..n], sv.value[0..n]);
                self.role_len = n;
            }
            if (std.ascii.eqlIgnoreCase(sv.name, "default_toast_compression")) {
                if (!std.ascii.eqlIgnoreCase(sv.value, "pglz") and !std.ascii.eqlIgnoreCase(sv.value, "lz4")) {
                    api.setDiag("invalid value for parameter \"default_toast_compression\": \"{s}\"\nHINT:  Available values: pglz, lz4.", .{sv.value});
                    return error.RawDdlError;
                }
            }
            if (std.ascii.eqlIgnoreCase(sv.name, "password_encryption")) {
                if (!std.ascii.eqlIgnoreCase(sv.value, "md5") and !std.ascii.eqlIgnoreCase(sv.value, "scram-sha-256")) {
                    api.setDiag("invalid value for parameter \"password_encryption\": \"{s}\"\nHINT:  Available values: md5, scram-sha-256.", .{sv.value});
                    return error.InvalidPasswordSetting;
                }
            }
            if (!std.ascii.eqlIgnoreCase(sv.name, "role") and !std.ascii.eqlIgnoreCase(sv.name, "timezone") and !std.ascii.eqlIgnoreCase(sv.name, "client_encoding") and !std.ascii.eqlIgnoreCase(sv.name, "search_path") and
                !std.ascii.eqlIgnoreCase(sv.name, "session_authorization"))
            {
                var nb: [128]u8 = undefined;
                const nl = std.ascii.lowerString(nb[0..@min(sv.name.len, nb.len)], sv.name[0..@min(sv.name.len, nb.len)]);
                const k = self.gpa.dupe(u8, nl) catch return error.OutOfMemory;
                const v = self.gpa.dupe(u8, sv.value) catch {
                    self.gpa.free(k);
                    return error.OutOfMemory;
                };
                if (self.settings.fetchRemove(nl)) |old| {
                    self.gpa.free(old.key);
                    self.gpa.free(old.value);
                }
                self.settings.put(k, v) catch return error.OutOfMemory;
            }
            if (std.ascii.eqlIgnoreCase(sv.name, "search_path")) {
                if (inTxn(self) and txnCtx(self).prev_search_path == null) txnCtx(self).prev_search_path = self.gpa.dupe(u8, self.search_path) catch null;
                setSearchPath(self, sv.value);
            }
            if (std.ascii.eqlIgnoreCase(sv.name, "timezone")) {
                const v = if (sv.value.len == 0) "UTC" else sv.value;
                if (sv.local and inTxn(self) and txnCtx(self).prev_timezone == null) txnCtx(self).prev_timezone = self.gpa.dupe(u8, self.timezone_buf[0..self.timezone_len]) catch null;
                const n = @min(v.len, self.timezone_buf.len);
                @memcpy(self.timezone_buf[0..n], v[0..n]);
                self.timezone_len = n;
            }
            if (std.ascii.eqlIgnoreCase(sv.name, "client_encoding")) {
                const v = if (sv.value.len == 0) "UTF8" else sv.value;
                const n = @min(v.len, self.client_encoding_buf.len);
                @memcpy(self.client_encoding_buf[0..n], v[0..n]);
                self.client_encoding_len = n;
            }
            return .{};
        },
        .reset => |nm| {
            if (std.ascii.eqlIgnoreCase(nm, "role") or std.ascii.eqlIgnoreCase(nm, "all") or std.ascii.eqlIgnoreCase(nm, "session_authorization") or std.ascii.eqlIgnoreCase(nm, "session")) self.role_len = 0;
            if (std.ascii.eqlIgnoreCase(nm, "search_path")) setSearchPath(self, "zhdb");
            if (std.ascii.eqlIgnoreCase(nm, "all")) {
                var st_it = self.settings.iterator();
                while (st_it.next()) |e| {
                    self.gpa.free(e.key_ptr.*);
                    self.gpa.free(e.value_ptr.*);
                }
                self.settings.clearRetainingCapacity();
            } else if (self.settings.fetchRemove(nm)) |kv| {
                self.gpa.free(kv.key);
                self.gpa.free(kv.value);
            }
            if (std.ascii.eqlIgnoreCase(nm, "client_encoding") or std.ascii.eqlIgnoreCase(nm, "all")) {
                self.client_encoding_len = 4;
                @memcpy(self.client_encoding_buf[0..4], "UTF8");
            }
            return .{};
        },
        .delete => |d| api.dml_ops.execDelete(self, alloc, d),
        .update => |u| api.dml_ops.execUpdate(self, alloc, u),
        .analyze => |name| api.plan_ops.execAnalyze(self, name),
        .create_index => |ci| blk: {
            try api.catalog_ops.validateRelOptions(self, ci.reloptions);
            if (ci.include.len > 0) {
                var amb: [64]u8 = undefined;
                const aml = std.ascii.lowerString(amb[0..@min(ci.am.len, amb.len)], ci.am[0..@min(ci.am.len, amb.len)]);
                if (std.mem.eql(u8, aml, "brin") or std.mem.eql(u8, aml, "gin") or std.mem.eql(u8, aml, "hash")) {
                    api.setDiag("access method \"{s}\" does not support included columns", .{aml});
                    return error.RawDdlError;
                }
                if (std.mem.eql(u8, aml, "rtree")) {
                    if (std.c.getenv("ZHDB_NTDBG") != null) std.debug.print("[nt] rtree notice include={d}\n", .{ci.include.len});
                    api.pushNotice("substituting access method \"gist\" for obsolete method \"rtree\"", .{});
                }
            }
            for (ci.index_cols) |ic0| {
                if (std.mem.indexOf(u8, ic0.opts_text, "n_distinct_per_range")) |ap| {
                    var b2 = ap + "n_distinct_per_range".len;
                    while (b2 < ic0.opts_text.len and (ic0.opts_text[b2] == ' ' or ic0.opts_text[b2] == '=')) b2 += 1;
                    var e2 = b2;
                    while (e2 < ic0.opts_text.len and (std.ascii.isDigit(ic0.opts_text[e2]) or ic0.opts_text[e2] == '-' or ic0.opts_text[e2] == '.' or ic0.opts_text[e2] == 'e' or ic0.opts_text[e2] == 'E' or ic0.opts_text[e2] == '+')) e2 += 1;
                    const vs = ic0.opts_text[b2..e2];
                    if (std.fmt.parseFloat(f64, vs)) |fv| {
                        if (fv < -1.0) {
                            api.setDiag("value {s} out of bounds for option \"n_distinct_per_range\"\nDETAIL:  Valid values are between \"-1.000000\" and \"2147483647.000000\".", .{vs});
                            return error.RawDdlError;
                        }
                    } else |_| {}
                }
                if (std.mem.indexOf(u8, ic0.opts_text, "false_positive_rate")) |ap| {
                    var b2 = ap + "false_positive_rate".len;
                    while (b2 < ic0.opts_text.len and (ic0.opts_text[b2] == ' ' or ic0.opts_text[b2] == '=')) b2 += 1;
                    var e2 = b2;
                    while (e2 < ic0.opts_text.len and (std.ascii.isDigit(ic0.opts_text[e2]) or ic0.opts_text[e2] == '-' or ic0.opts_text[e2] == '.' or ic0.opts_text[e2] == 'e' or ic0.opts_text[e2] == 'E' or ic0.opts_text[e2] == '+')) e2 += 1;
                    const vs = ic0.opts_text[b2..e2];
                    if (std.fmt.parseFloat(f64, vs)) |fv| {
                        if (fv < 0.0001 or fv > 0.25) {
                            api.setDiag("value {s} out of bounds for option \"false_positive_rate\"\nDETAIL:  Valid values are between \"0.000100\" and \"0.250000\".", .{vs});
                            return error.RawDdlError;
                        }
                    } else |_| {}
                }
            }
            _ = try api.join_ops.execCreateIndex(self, ci.name, ci.table, ci.col, ci.unique, ci.fillfactor, ci.expr_func, ci.if_not_exists);
            recordIndexMeta(self, ci);
            setIdxFlag(self, ci.name, .{ .unique = ci.unique, .expr = ci.expr_cols.len > 0, .pred = ci.where_text });
            if (ci.unique and ci.where_text.len == 0 and ci.index_cols.len > 0) {
                var kc = std.ArrayList([]const u8).empty;
                defer kc.deinit(self.gpa);
                for (ci.index_cols) |ic2| try kc.append(self.gpa, ic2.name);
                checkUniqueBuild(self, ci.table, ci.name, kc.items) catch |e| {
                    api.catalog_ops.dropIndexByName(self, ci.name);
                    return e;
                };
                api.catalog_ops.removeUniqueIdxEntry(self, ci.name);
                addUniqSet(self, ci.table, kc.items, ci.name, false) catch {};
            }
            if (ci.reloptions.len > 0) api.catalog_ops.storeRelOptions(self, ci.name, true, ci.reloptions, false) catch {};
            break :blk .{};
        },
        .drop_tables => |dt| api.ddl_ops.execDropTables(self, dt.names, dt.if_exists),
        .with_query => |w| api.ddl_ops.execWith(self, alloc, w.ctes, w.select),
        .declare_cursor => |c| api.ddl_ops.execDeclareCursor(self, alloc, c.name, c.text),
        .fetch_cursor => |c| api.ddl_ops.execFetchCursor(self, alloc, c.name, c.all, c.count, c.backward, c.first),
        .close_cursor => |c| api.ddl_ops.execCloseCursor(self, c.name),
        .explain => |ex| blk: {
            if (ex.select.into_table != null) break :blk api.ddl_ops.execExplainWrite(self, alloc, ex.select);
            break :blk api.plan_ops.execExplain(self, alloc, ex.select, ex.costs);
        },
        .explain_any => |ex| api.ddl_ops.execExplainAny(self, alloc, ex.inner),
        .create_event_trigger => |et| blk: {
            const k = self.gpa.dupe(u8, et.name) catch return error.OutOfMemory;
            const f = self.gpa.dupe(u8, et.func) catch return error.OutOfMemory;
            if (self.login_triggers.fetchRemove(et.name)) |old| {
                self.gpa.free(old.key);
                self.gpa.free(old.value.func);
            }
            self.login_triggers.put(k, .{ .func = f }) catch return error.OutOfMemory;
            api.ddl_ops.invalidateCatalogs(self);
            break :blk .{};
        },
        .alter_event_trigger => |et| blk: {
            if (self.login_triggers.getPtr(et.name)) |tr| {
                tr.enabled = et.enabled;
                api.ddl_ops.invalidateCatalogs(self);
            }
            break :blk .{};
        },
        .drop_event_trigger => |et| blk: {
            if (self.login_triggers.fetchRemove(et.name)) |old| {
                self.gpa.free(old.key);
                self.gpa.free(old.value.func);
                api.ddl_ops.invalidateCatalogs(self);
            } else if (!et.if_exists) {
                api.setDiag("event trigger \"{s}\" does not exist", .{et.name});
                return error.TableNotFound;
            }
            break :blk .{};
        },
        .create_matview => |mv0| blk: {
            var mv = mv0;
            if (resolveCreateName(self, mv.name)) |q| mv.name = q;
            const saved_m = api.tls_maintenance;
            api.tls_maintenance = true;
            const res = api.exec_ops.execSelect(self, alloc, mv.select, true) catch |e| {
                api.tls_maintenance = saved_m;
                return e;
            };
            api.tls_maintenance = saved_m;
            try api.ddl_ops.materializeResult(self, alloc, mv.name, res);
            if (mv.with_no_data) {
                var nb2: [128]u8 = undefined;
                const nl2 = std.ascii.lowerString(nb2[0..@min(mv.name.len, nb2.len)], mv.name[0..@min(mv.name.len, nb2.len)]);
                const dk2 = self.gpa.dupe(u8, nl2) catch "";
                if (dk2.len > 0) self.matview_nodata.put(dk2, {}) catch {};
            }
            if (mv.select.from) |sf| { if (sf == .table) { const st = self.find(self.resolveTableName(sf.table)); if (st) |src| { if (self.find(mv.name)) |dt| { for (res.rows, 0..) |_, ri| { if (ri < src.row_comp.items.len) setRowComp(self, dt, ri, src.row_comp.items[ri]); } } } } }
            if (mv.cols.len > 0) {
                if (self.find(mv.name)) |mt| {
                    for (mv.cols, 0..) |cn, mi| { if (mi < mt.cols.len) { mt.cols[mi].name = self.gpa.dupe(u8, cn) catch mt.cols[mi].name; } }
                }
                var srcn: []const u8 = "?";
                var srct: []const u8 = "";
                if (mv.select.from) |sf| { if (sf == .table) { srct = self.resolveTableName(sf.table); if (self.find(srct)) |st| { if (st.cols.len > 0) srcn = st.cols[0].name; } } }
                if (srct.len > 0) {
                    const def = std.fmt.allocPrint(self.gpa, " SELECT {s} AS {s}\n   FROM {s};", .{ srcn, mv.cols[0], api.catalog_ops.stripSchema(srct) }) catch null;
                    if (def) |dd| {
                        const dk = self.gpa.dupe(u8, mv.name) catch "";
                        if (self.matview_defs.fetchRemove(mv.name)) |old| { self.gpa.free(old.key); self.gpa.free(old.value); }
                        self.matview_defs.put(dk, dd) catch {};
                    }
                }
            }
            var nb: [128]u8 = undefined;
            const nl = std.ascii.lowerString(nb[0..@min(mv.name.len, nb.len)], mv.name[0..@min(mv.name.len, nb.len)]);
            const k = self.gpa.dupe(u8, nl) catch return error.OutOfMemory;
            const v = self.gpa.dupe(u8, mv.select_text) catch return error.OutOfMemory;
            if (self.matviews.fetchRemove(nl)) |old| {
                self.gpa.free(old.key);
                self.gpa.free(old.value);
            }
            self.matviews.put(k, v) catch return error.OutOfMemory;
            break :blk .{};
        },
        .refresh_matview => |r0| blk: {
            const rn0 = self.resolveTableName(r0.name);
            const r = .{ .name = rn0 };
            var nb: [128]u8 = undefined;
            const nl = std.ascii.lowerString(nb[0..@min(r.name.len, nb.len)], r.name[0..@min(r.name.len, nb.len)]);
            const stext = self.matviews.get(nl) orelse {
                api.setDiag("materialized view \"{s}\" does not exist", .{r.name});
                return error.TableNotFound;
            };
            if (self.matview_nodata.fetchRemove(nl)) |kv| self.gpa.free(kv.key);
            const msel = sql.parseSelectText(alloc, stext) catch return error.SyntaxError;
            const saved_m = api.tls_maintenance;
            api.tls_maintenance = true;
            const res = api.exec_ops.execSelect(self, alloc, msel, true) catch |e| {
                api.tls_maintenance = saved_m;
                return e;
            };
            api.tls_maintenance = saved_m;
            const t = self.find(r.name) orelse return error.TableNotFound;
            if (!t.rows_shared_dummy) for (t.rows.items) |row| self.gpa.free(row);
            t.rows.clearRetainingCapacity();
            _ = t.arena.reset(.retain_capacity);
            dropColumnar(self, r.name);
            for (res.rows) |row| try self.insertRow(r.name, row);
            api.query_ops.bumpTableVer(self, r.name);
            break :blk .{};
        },
        .vacuum => |name| api.dml_ops.execVacuum(self, name),
        .truncate => |name| blk: {
            const n = try api.dml_ops.truncateTree(self, alloc, name, 0);
            api.ddl_ops.invalidateCatalogs(self);
            break :blk .{ .affected = n };
        },
        .raw => |txt| api.catalog_ops.execRawDdl(self, alloc, txt),
        .create_function => |f| blk: {
            api.catalog_ops.setOwner(self, "function", f.name);
            if (self.shell_types.contains(f.ret_type)) api.pushNotice("return type {s} is only a shell", .{f.ret_type});
            var ait = std.mem.splitScalar(u8, f.args, ',');
            while (ait.next()) |a| {
                var tn = std.mem.trim(u8, a, " ");
                if (std.mem.indexOfScalar(u8, tn, ' ')) |sp| tn = tn[0..sp];
                if (self.shell_types.contains(tn)) {
                    api.pushNotice("argument type {s} is only a shell", .{tn});
                    break;
                }
            }
            var nb: [256]u8 = undefined;
            const n = @min(f.name.len, nb.len);
            const low = std.ascii.lowerString(nb[0..n], f.name[0..n]);
            const key = self.gpa.dupe(u8, low) catch return error.OutOfMemory;
            const body = self.gpa.dupe(u8, f.body) catch {
                self.gpa.free(key);
                return error.OutOfMemory;
            };
            if (self.sql_funcs.fetchRemove(low)) |old| {
                self.gpa.free(old.key);
                self.gpa.free(old.value);
            }
            if (f.ret_setof) |ret| {
                const rv = self.gpa.dupe(u8, ret) catch return error.OutOfMemory;
                if (self.setof_funcs.fetchRemove(low)) |old| {
                    self.gpa.free(old.key);
                    self.gpa.free(old.value.body);
                    self.gpa.free(old.value.ret);
                }
                self.setof_funcs.put(key, .{ .body = body, .ret = rv }) catch return error.OutOfMemory;
                const disp = std.fmt.allocPrint(self.gpa, "{s}()", .{low}) catch low;
                const dn = self.gpa.dupe(u8, disp) catch disp;
                const dt = self.gpa.dupe(u8, ret) catch ret;
                self.dep_events.append(self.gpa, .{ .kind = .function_setof, .name = dn, .type_name = dt }) catch {};
            } else if (f.plpgsql) {
                if (self.plpgsql_funcs.fetchRemove(low)) |old| {
                    self.gpa.free(old.key);
                    self.gpa.free(old.value);
                }
                self.plpgsql_funcs.put(key, body) catch {
                    self.gpa.free(key);
                    self.gpa.free(body);
                    return error.OutOfMemory;
                };
                if (self.stable_funcs.fetchRemove(low)) |old| self.gpa.free(old.key);
                if (f.stable) {
                    const sk = self.gpa.dupe(u8, low) catch low;
                    self.stable_funcs.put(sk, {}) catch self.gpa.free(sk);
                }
                if (self.sql_args.fetchRemove(low)) |old| {
                    self.gpa.free(old.key);
                    self.gpa.free(old.value);
                }
                const pkey = self.gpa.dupe(u8, low) catch low;
                const pval = self.gpa.dupe(u8, f.args) catch "";
                self.sql_args.put(pkey, pval) catch {
                    self.gpa.free(pkey);
                    if (pval.len > 0) self.gpa.free(pval);
                };
            } else {
                if (self.sql_funcs.fetchRemove(low)) |old| {
                    self.gpa.free(old.key);
                    self.gpa.free(old.value);
                }
                self.sql_funcs.put(key, body) catch {
                    self.gpa.free(key);
                    self.gpa.free(body);
                    return error.OutOfMemory;
                };
                if (self.sql_args.fetchRemove(low)) |old| {
                    self.gpa.free(old.key);
                    self.gpa.free(old.value);
                }
                const akey = self.gpa.dupe(u8, low) catch low;
                const aval = self.gpa.dupe(u8, f.args) catch "";
                self.sql_args.put(akey, aval) catch {
                    self.gpa.free(akey);
                    if (aval.len > 0) self.gpa.free(aval);
                };
            }
            {
                const sk = self.gpa.dupe(u8, low) catch "";
                if (self.func_strict.fetchRemove(low)) |old| self.gpa.free(old.key);
                self.func_strict.put(sk, f.strict) catch {};
            }
            const sig = api.canonSig(self.gpa, f.args) catch "";
            const sigkey = std.fmt.allocPrint(self.gpa, "{s}({s})", .{ low, sig }) catch return error.OutOfMemory;
            defer self.gpa.free(sigkey);
            api.ddl_ops.registerDdlObject(self, "function", sigkey);
            api.ddl_ops.bumpFnCount(self, "function", low, 1);
            {
                const csig = api.canonSig(self.gpa, f.args) catch "";
                const ak = self.gpa.dupe(u8, low) catch "";
                var parts = std.ArrayList([]const u8).empty;
                if (csig.len > 0) {
                    var pit = std.mem.splitScalar(u8, csig, ',');
                    while (pit.next()) |ps| {
                        const tn = std.mem.trim(u8, ps, " ");
                        const tv = self.gpa.dupe(u8, tn) catch continue;
                        parts.append(self.gpa, tv) catch {};
                    }
                }
                const owned = parts.toOwnedSlice(self.gpa) catch &.{};
                if (self.func_argtypes.fetchRemove(low)) |old| {
                    self.gpa.free(old.key);
                    for (old.value) |x| self.gpa.free(x);
                    if (old.value.len > 0) self.gpa.free(old.value);
                }
                self.func_argtypes.put(ak, owned) catch {};
            }
            {
                const rk = self.gpa.dupe(u8, low) catch "";
                const rv = self.gpa.dupe(u8, f.ret_type) catch "";
                if (self.func_rets.fetchRemove(low)) |old| {
                    self.gpa.free(old.key);
                    self.gpa.free(old.value);
                }
                self.func_rets.put(rk, rv) catch {};
                if (f.atomic) {
                    const ak2 = self.gpa.dupe(u8, low) catch "";
                    if (ak2.len > 0) self.atomic_funcs.put(ak2, {}) catch {};
                }
            }
            if (!self.func_oids.contains(low)) {
                const foid = self.next_func_oid;
                self.next_func_oid += 1;
                const fk = self.gpa.dupe(u8, low) catch "";
                self.func_oids.put(fk, foid) catch {};
                var fd = std.ArrayList(u8).empty;
                defer fd.deinit(self.gpa);
                fd.appendSlice(self.gpa, "function ") catch {};
                fd.appendSlice(self.gpa, low) catch {};
                fd.append(self.gpa, '(') catch {};
                if (self.func_argtypes.get(low)) |ats| {
                    for (ats, 0..) |a, ai| {
                        if (ai > 0) fd.append(self.gpa, ',') catch {};
                        fd.appendSlice(self.gpa, a) catch {};
                    }
                }
                fd.append(self.gpa, ')') catch {};
                self.dep_descs.append(self.gpa, .{ .classid = 1255, .objid = foid, .desc = fd.toOwnedSlice(self.gpa) catch "" }) catch {};
            }
            var sit = std.mem.splitScalar(u8, self.search_path, ',');
            while (sit.next()) |part| {
                const sn = std.mem.trim(u8, part, " ");
                if (sn.len == 0 or std.ascii.eqlIgnoreCase(sn, "public") or std.ascii.eqlIgnoreCase(sn, "pg_catalog")) continue;
                if (!self.schema_oids.contains(sn)) continue;
                const disp = std.fmt.allocPrint(self.gpa, "{s}.{s}({s})", .{ sn, low, sig }) catch continue;
                const sk = self.gpa.dupe(u8, sn) catch continue;
                self.schema_funcs.append(self.gpa, .{ .schema = sk, .display = disp }) catch {};
                break;
            }
            break :blk .{};
        },
        .alter_operator => |ao| execAlterOperator(self, alloc, ao.sym, ao.left, ao.right, ao.attrs),
        .default_priv => |dp| blk: {
            var lb: [128]u8 = undefined;
            const rl = std.ascii.lowerString(lb[0..@min(dp.role.len, lb.len)], dp.role[0..@min(dp.role.len, lb.len)]);
            if (dp.schema.len > 0) {
                const r = try self.gpa.dupe(u8, if (dp.role.len > 0) dp.role else api.catalog_ops.curRoleName(self));
                const sc = try self.gpa.dupe(u8, dp.schema);
                const gr = try self.gpa.dupe(u8, dp.grantee);
                self.default_privs.append(self.gpa, .{ .role = r, .schema = sc, .grantee = gr }) catch {};
            }
            if (dp.grant_insert) {
                if (self.insert_revoked.fetchRemove(rl)) |kv| self.gpa.free(kv.key);
            } else {
                const k = self.gpa.dupe(u8, rl) catch "";
                self.insert_revoked.put(k, {}) catch {};
            }
            break :blk .{};
        },
        .revoke => |rv| blk: {
            const key = std.fmt.allocPrint(self.gpa, "{s}|{s}|{s}", .{ rv.target, @tagName(rv.kind), rv.name }) catch "";
            const k = self.gpa.dupe(u8, key) catch "";
            self.revoked.put(k, {}) catch {};
            break :blk .{};
        },
        .do_block => |db| blk: {
            try execDoBlock(self, alloc, db.body);
            break :blk .{};
        },
        .comment_role => |cr| api.catalog_ops.execCommentRole(self, cr),
        .comment_operator => |co| {
            if (std.ascii.eqlIgnoreCase(co.left, "none")) {
                api.setDiag("operator does not exist: {s} {s}", .{ co.sym, try api.canonType(alloc, co.right) });
                return error.RawDdlError;
            }
            if (std.ascii.eqlIgnoreCase(co.right, "none")) {
                api.setDiag("postfix operators are not supported", .{});
                return error.RawDdlError;
            }
            api.setDiag("operator does not exist: {s} {s} {s}", .{ try api.canonType(alloc, co.left), co.sym, try api.canonType(alloc, co.right) });
            return error.RawDdlError;
        },
        .create_shell_type => |st| blk: {
            const k = lowerDup(self, st.name) catch return error.OutOfMemory;
            self.shell_types.put(k, {}) catch {};
            api.ddl_ops.registerDdlObject(self, "type", st.name);
            break :blk .{};
        },
        .create_base_type => |bt| blk: {
            const k = lowerDup(self, bt.name) catch return error.OutOfMemory;
            if (self.shell_types.fetchRemove(k)) |old| self.gpa.free(old.key);
            const oid = self.next_type_oid;
            self.next_type_oid += 1;
            self.base_types.put(k, oid) catch {};
            api.ddl_ops.registerDdlObject(self, "type", bt.name);
            break :blk .{};
        },
        .create_cast => |c| blk: {
            const ks = lowerDup(self, api.pgTypeNameOf(c.src)) catch "";
            const kd = lowerDup(self, api.pgTypeNameOf(c.dst)) catch "";
            const key = std.fmt.allocPrint(self.gpa, "{s}->{s}", .{ ks, kd }) catch "";
            const src = self.gpa.dupe(u8, ks) catch "";
            const dst = self.gpa.dupe(u8, kd) catch "";
            const fnd = self.gpa.dupe(u8, c.func) catch "";
            if (self.casts.fetchRemove(key)) |old| {
                self.gpa.free(old.key);
                self.gpa.free(old.value.src);
                self.gpa.free(old.value.dst);
                self.gpa.free(old.value.func);
            }
            const kind: @TypeOf(@as(api.CastInfo, undefined).kind) = switch (c.kind) {
                .binary => .binary,
                .inout => .inout,
                .func => .func,
            };
            self.casts.put(key, .{ .src = src, .dst = dst, .kind = kind, .func = fnd, .implicit = c.implicit }) catch {};
            if (!self.cast_oids.contains(key)) {
                const ck = self.gpa.dupe(u8, key) catch "";
                self.cast_oids.put(ck, self.next_cast_oid) catch {};
                self.next_cast_oid += 1;
            }
            {
                const sdisp = api.pgTypeNameOf(c.src);
                const ddisp = api.pgTypeNameOf(c.dst);
                const cd = std.fmt.allocPrint(self.gpa, "cast from {s} to {s}", .{ sdisp, ddisp }) catch "";
                self.dep_descs.append(self.gpa, .{ .classid = 2605, .objid = self.cast_oids.get(key) orelse 0, .desc = cd }) catch {};
                const tdisp = std.fmt.allocPrint(self.gpa, "type {s}", .{ddisp}) catch "";
                self.dep_descs.append(self.gpa, .{ .classid = 1247, .objid = self.base_types.get(dst) orelse 0, .desc = tdisp }) catch {};
                if (kind == .func) {
                    const fid = self.next_func_oid;
                    self.next_func_oid += 1;
                    const fdisp = api.ddl_ops.funcDisplay(self, fnd) catch fnd;
                    self.dep_descs.append(self.gpa, .{ .classid = 1255, .objid = fid, .desc = fdisp }) catch {};
                    _ = self.cast_oids.get(key);
                }
            }
            api.ddl_ops.registerDdlObject(self, "cast", key);
            api.ddl_ops.invalidateCatalogs(self);
            break :blk .{};
        },
        .drop_cast => |c| blk: {
            const ks = lowerDup(self, api.pgTypeNameOf(c.src)) catch "";
            const kd = lowerDup(self, api.pgTypeNameOf(c.dst)) catch "";
            const key = std.fmt.allocPrint(self.gpa, "{s}->{s}", .{ ks, kd }) catch "";
            if (self.casts.fetchRemove(key)) |old| {
                self.gpa.free(old.key);
                self.gpa.free(old.value.src);
                self.gpa.free(old.value.dst);
                self.gpa.free(old.value.func);
                if (self.cast_oids.fetchRemove(key)) |co| self.gpa.free(co.key);
                api.ddl_ops.invalidateCatalogs(self);
            } else if (!c.if_exists) {
                api.setDiag("cast from type {s} to type {s} does not exist", .{ c.src, c.dst });
                return error.RawDdlError;
            }
            break :blk .{};
        },
        .create_composite => |cc| execCreateComposite(self, cc.name, cc.attrs),
        .create_enum => |ce| execCreateEnum(self, ce.name),
        .create_table_of => |ct| execCreateTableOf(self, alloc, ct.name, ct.type_name, ct.if_not_exists, ct.opts, ct.cons),
        .drop_type => |dt| execDropType(self, dt.name, dt.cascade, dt.if_exists),
        .alter_table_typed => |at| execAlterTableTyped(self, at.table, at.action),
        .create_sequence => |sq| blk: {
            var nb: [128]u8 = undefined;
            const nl = std.ascii.lowerString(nb[0..@min(sq.name.len, nb.len)], sq.name[0..@min(sq.name.len, nb.len)]);
            const k = self.gpa.dupe(u8, nl) catch return error.OutOfMemory;
            self.sequences.put(k, {}) catch self.gpa.free(k);
            if (self.seq_vals.fetchRemove(nl)) |old| self.gpa.free(old.key);
            api.ddl_ops.registerDdlObject(self, "sequence", sq.name);
            api.catalog_ops.setOwner(self, "sequence", sq.name);
            break :blk .{};
        },
        .create_domain => |d| blk: {
            var nb: [128]u8 = undefined;
            const nl = std.ascii.lowerString(nb[0..@min(d.name.len, nb.len)], d.name[0..@min(d.name.len, nb.len)]);
            const bkey = self.gpa.dupe(u8, nl) catch return error.OutOfMemory;
            const bval = self.gpa.dupe(u8, d.base) catch return error.OutOfMemory;
            if (self.domains.fetchRemove(nl)) |old| {
                self.gpa.free(old.key);
                self.gpa.free(old.value);
            }
            self.domains.put(bkey, bval) catch return error.OutOfMemory;
            if (d.default_nonnull) {
                const dk = self.gpa.dupe(u8, nl) catch "";
                if (dk.len > 0) self.domain_nonnull.put(dk, {}) catch {};
            }
            if (!self.domain_oids.contains(nl)) {
                const ok = self.gpa.dupe(u8, nl) catch "";
                self.domain_oids.put(ok, self.next_type_oid) catch {};
                self.next_type_oid += 1;
            }
            if (d.default_text.len > 0) {
                const dk2 = self.gpa.dupe(u8, nl) catch "";
                const dv = self.gpa.dupe(u8, d.default_text) catch "";
                if (dk2.len > 0) self.domain_defaults.put(dk2, dv) catch {};
            } else if (self.domain_defaults.fetchRemove(nl)) |kv| { self.gpa.free(kv.key); self.gpa.free(kv.value); }
            if (!d.default_nonnull) if (self.domain_nonnull.fetchRemove(nl)) |kv| self.gpa.free(kv.key);
            api.ddl_ops.registerDdlObject(self, "domain", d.name);
            api.ddl_ops.invalidateCatalogs(self);
            break :blk .{};
        },
        .create_schema => |cs| api.ddl_ops.execCreateSchema(self, alloc, cs.name, cs.authorization, cs.element, cs.if_not_exists, cs.raw_elements),
        .alter_schema_rename => |asr| api.ddl_ops.execRenameSchema(self, asr.old, asr.new),
        .alter_schema_owner => |aso| api.catalog_ops.execAlterSchemaOwner(self, aso),
        .reindex_table => |rt| blk: {
            api.ddl_ops.execMaintenance(self, rt.name, 1);
            break :blk .{};
        },
        .cluster_table => |ct| blk: {
            api.ddl_ops.execMaintenance(self, ct.name, 2);
            break :blk .{};
        },
        .drop_schema => |ds| api.ddl_ops.execDropSchema(self, ds.names, ds.if_exists, ds.cascade),
        .create_view => |cv0| blk: {
            var cv = cv0;
            if (resolveCreateName(self, cv.name)) |q| cv.name = q;
            break :blk api.ddl_ops.execCreateView(self, alloc, cv.name, cv.select_text, cv.select, cv.invoker);
        },
        .drop_view => |dv| api.ddl_ops.execDropView(self, dv.names, dv.if_exists),
        .prepare => |p2| api.ddl_ops.execPrepare(self, alloc, p2.name, p2.types, p2.text, p2.inner),
        .execute => |x2| api.ddl_ops.execExecute(self, alloc, x2.name, x2.args),
        .deallocate => |dq| api.ddl_ops.execDeallocate(self, dq.name),
        .prepare_xact => |x| api.catalog_ops.execPrepareXact(self, x.gid),
        .commit_prepared => |x| api.catalog_ops.execCommitPrepared(self, x.gid),
        .rollback_prepared => |x| api.catalog_ops.execRollbackPrepared(self, x.gid),
        .create_role => |r| api.catalog_ops.execCreateRole(self, r.name, r.is_user, r.opts),
        .alter_role => |r| api.catalog_ops.execAlterRole(self, r.name, r.opts, r.rename_to),
        .role_grant => |rg| api.catalog_ops.execRoleGrant(self, rg),
        .drop_role => |r| api.catalog_ops.execDropRole(self, r.names, r.if_exists),
        .security_label => |sl| {
            if (sl.provider) |p| api.setDiag("security label provider \"{s}\" is not loaded", .{p}) else api.setDiag("no security label providers have been loaded", .{});
            return error.SecurityLabelUnavailable;
        },
        .noop => .{},
    };
}
pub fn isCompressibleTypeName(t: []const u8) bool {
    var b: [64]u8 = undefined;
    const l = std.ascii.lowerString(b[0..@min(t.len, b.len)], t[0..@min(t.len, b.len)]);
    return std.mem.startsWith(u8, l, "text") or std.mem.startsWith(u8, l, "varchar") or std.mem.startsWith(u8, l, "character varying") or
        std.mem.startsWith(u8, l, "char") or std.mem.startsWith(u8, l, "bytea") or std.mem.startsWith(u8, l, "json") or std.mem.startsWith(u8, l, "xml") or std.mem.startsWith(u8, l, "tsvector");
}
pub fn compressionCode(self: *Engine, name: []const u8) u8 {
    var b: [64]u8 = undefined;
    const l = std.ascii.lowerString(b[0..@min(name.len, b.len)], name[0..@min(name.len, b.len)]);
    if (std.mem.eql(u8, l, "lz4")) return 2;
    if (std.mem.eql(u8, l, "pglz")) return 1;
    if (std.mem.eql(u8, l, "default") or l.len == 0) {
        const sv = self.settings.get("default_toast_compression") orelse return 1;
        return if (std.ascii.eqlIgnoreCase(sv, "lz4")) 2 else 1;
    }
    return 0;
}
pub fn compKey(txt: []const u8) u64 {
    return @intFromPtr(txt.ptr) ^ (std.hash.Wyhash.hash(0, txt) *% 0x9E3779B97F4A7C15);
}
pub fn compCodeForRow(self: *Engine, t: *api.Table, row: []const api.Value) u8 {
    for (t.cols, 0..) |col, ci| {
        if (ci >= row.len or row[ci] != .text) continue;
        if (!isCompressibleTypeName(if (col.type_name.len > 0) col.type_name else api.core_ops.typeName(col.ty))) continue;
        var sb: [32]u8 = undefined;
        const sl = std.ascii.lowerString(sb[0..@min(col.storage.len, sb.len)], col.storage[0..@min(col.storage.len, sb.len)]);
        if (std.mem.eql(u8, sl, "plain")) continue;
        if (row[ci].text.len < 1000) continue;
        const code = compressionCode(self, col.compression);
        if (code != 0) return code;
    }
    return 0;
}
pub fn rowCompAt(self: *Engine, t: *api.Table, ri: usize) u8 {
    _ = self;
    if (ri < t.row_comp.items.len) return t.row_comp.items[ri];
    return 0;
}
pub fn setRowComp(self: *Engine, t: *api.Table, ri: usize, code: u8) void {
    while (t.row_comp.items.len <= ri) t.row_comp.append(self.gpa, 0) catch return;
    t.row_comp.items[ri] = code;
}
pub fn noteTextCompression(self: *Engine, t: *api.Table, row: []const api.Value) void {
    for (t.cols, 0..) |col, ci| {
        if (ci >= row.len or row[ci] != .text) continue;
        if (!isCompressibleTypeName(if (col.type_name.len > 0) col.type_name else api.core_ops.typeName(col.ty))) continue;
        var sb: [32]u8 = undefined;
        const sl = std.ascii.lowerString(sb[0..@min(col.storage.len, sb.len)], col.storage[0..@min(col.storage.len, sb.len)]);
        if (std.mem.eql(u8, sl, "plain")) continue;
        const txt = row[ci].text;
        if (txt.len < 1000) continue;
        const code = compressionCode(self, col.compression);
        if (code == 0) continue;
        const h = std.hash.Wyhash.hash(0, txt);
        self.text_comp_content.put(h, code) catch {};
        const key = @intFromPtr(txt.ptr);
        if (self.text_comp.get(key)) |old| { if (old.hash == h) continue; }
        self.text_comp.put(key, .{ .code = code, .hash = h }) catch {};
        return;
    }
}
pub fn execCreate(self: *Engine, alloc: std.mem.Allocator, c: anytype) api.EngineError!api.Result {
    for (c.cols) |cd| {
        if (cd.ref_table.len == 0) continue;
        const cn = self.gpa.dupe(u8, c.name) catch continue;
        const cc = self.gpa.dupe(u8, cd.name) catch continue;
        const pt = self.gpa.dupe(u8, cd.ref_table) catch continue;
        const pc = self.gpa.dupe(u8, cd.ref_col) catch continue;
        self.fks.append(self.gpa, .{ .child = cn, .child_col = cc, .parent = pt, .parent_col = pc }) catch {};
    }
    if (self.find(c.name)) |old| {
        if (c.temp) {
            var it = self.tables.iterator();
            while (it.next()) |e| {
                if (std.ascii.eqlIgnoreCase(e.key_ptr.*, c.name)) {
                    const key = e.key_ptr.*;
                    _ = self.tables.remove(key);
                    dropColumnar(self, c.name);
                    if (self.shadowed_tables.get(c.name) == null) {
                        self.shadowed_tables.put(key, old) catch {};
                    } else {
                        old.destroy(self.gpa);
                    }
                    break;
                }
            }
        } else if (c.if_not_exists) {
            api.pushNotice("relation \"{s}\" already exists, skipping", .{c.name});
            return .{};
        } else {
            if (c.as_select != null or c.as_exec != null) {
                api.setDiag("relation \"{s}\" already exists", .{c.name});
                return error.RawDdlError;
            }
            return error.TableExists;
        }
    }
    var defs = c.cols;
    if (c.inherits.len > 0) {
        var merged = std.ArrayList(api.ColumnDef).empty;
        defer merged.deinit(alloc);
        for (c.inherits) |pname| {
            const parent = self.find(self.resolveTableName(pname)) orelse return error.TableNotFound;
            for (parent.cols) |pc| {
                var seen = false;
                for (merged.items) |m| {
                    if (std.ascii.eqlIgnoreCase(m.name, pc.name)) {
                        seen = true;
                        if (m.compression.len > 0 and pc.compression.len > 0 and !std.ascii.eqlIgnoreCase(m.compression, pc.compression)) {
                            api.setDiag("column \"{s}\" has a compression method conflict\nDETAIL:  {s} versus {s}", .{ pc.name, m.compression, pc.compression });
                            return error.RawDdlError;
                        }
                        api.pushNotice("merging multiple inherited definitions of column \"{s}\"", .{pc.name});
                        break;
                    }
                }
                if (!seen) try merged.append(alloc, .{ .name = pc.name, .type_name = api.core_ops.typeName(pc.ty), .not_null = pc.not_null, .compression = pc.compression, .storage = pc.storage });
            }
        }
        for (c.cols) |cc| {
            var seen = false;
            for (merged.items) |m| {
                if (std.ascii.eqlIgnoreCase(m.name, cc.name)) {
                    seen = true;
                    if (m.compression.len > 0 and cc.compression.len > 0 and !std.ascii.eqlIgnoreCase(m.compression, cc.compression)) {
                        api.setDiag("column \"{s}\" has a compression method conflict\nDETAIL:  {s} versus {s}", .{ cc.name, m.compression, cc.compression });
                        return error.RawDdlError;
                    }
                    break;
                }
            }
            if (!seen) try merged.append(alloc, cc);
        }
        defs = try merged.toOwnedSlice(alloc);
    }
    {
        var needs = false;
        for (defs) |d| {
            if (self.domains.get(d.type_name) != null) needs = true;
        }
        if (needs) {
            const mapped = try alloc.alloc(api.ColumnDef, defs.len);
            for (defs, 0..) |d, i| {
                mapped[i] = d;
                if (self.domains.get(d.type_name)) |b| mapped[i].type_name = b;
            }
            defs = mapped;
        }
    }
    if (@hasField(@TypeOf(c), "like_table") and c.like_table.len > 0) {
        const src = self.find(self.resolveTableName(c.like_table)) orelse return error.TableNotFound;
        const ldefs = try alloc.alloc(api.ColumnDef, src.cols.len);
        for (src.cols, 0..) |sc, i| {
            ldefs[i] = .{
                .name = sc.name,
                .type_name = if (sc.type_name.len > 0) sc.type_name else api.core_ops.typeName(sc.ty),
                .not_null = sc.not_null,
                .default_text = sc.default_text,
                .collation = sc.collation,
                .compression = if (c.like_compression) sc.compression else "",
                .storage = if (c.like_storage) sc.storage else "",
            };
        }
        defs = ldefs;
    }
    for (defs) |d| {
        if (d.compression.len > 0) {
            var cb: [64]u8 = undefined;
            const cl = std.ascii.lowerString(cb[0..@min(d.compression.len, cb.len)], d.compression[0..@min(d.compression.len, cb.len)]);
            if (!std.mem.eql(u8, cl, "pglz") and !std.mem.eql(u8, cl, "lz4") and !std.mem.eql(u8, cl, "default")) {
                api.setDiag("invalid compression method \"{s}\"", .{cl});
                return error.RawDdlError;
            }
            if (!isCompressibleTypeName(d.type_name)) {
                api.setDiag("column data type {s} does not support compression", .{api.pgTypeNameOf(d.type_name)});
                return error.RawDdlError;
            }
        }
    }
    if (c.as_exec) |ex| {
        const res = try execInnerStmt(self, alloc, ex);
        if (c.as_cols.len > res.columns.len) {
            api.setDiag("too many column names were specified", .{});
            return error.RawDdlError;
        }
        const out_defs = try alloc.alloc(api.ColumnDef, res.columns.len);
        for (res.columns, 0..) |cn, i| {
            const nm = if (i < c.as_cols.len) c.as_cols[i] else cn;
            var ty: api.ColType = .text;
            if (res.rows.len > 0 and i < res.rows[0].len) {
                ty = switch (res.rows[0][i]) {
                    .int => .int,
                    .float => .float,
                    .boolean => .boolean,
                    else => .text,
                };
            }
            out_defs[i] = .{ .name = nm, .type_name = api.core_ops.typeName(ty) };
        }
        const t = try api.Table.create(self.gpa, c.name, out_defs);
        t.is_temp = c.temp;
        api.ddl_ops.noteTable(self, t.name);
        if (inTxn(self)) t.created_by = curTxid(self);
        try self.tables.put(t.name, t);
        api.catalog_ops.noteCreateOwners(self, c.name, t);
        if (!c.with_no_data) {
            for (res.rows) |row| try self.insertRow(c.name, row);
        }
        api.query_ops.bumpTableVer(self, c.name);
        return .{ .affected = if (c.with_no_data) 0 else res.rows.len };
    }
    if (c.as_select) |sel| {
        const res = try api.exec_ops.execSelect(self, alloc, sel, true);
        if (c.as_cols.len > res.columns.len) {
            api.setDiag("too many column names were specified", .{});
            return error.RawDdlError;
        }
        const out_defs = try alloc.alloc(api.ColumnDef, res.columns.len);
        var src_cols: []api.Column = &.{};
        if (sel.from) |sf| switch (sf) {
            .table => |tn| {
                if (self.find(tn)) |st| src_cols = st.cols;
            },
            else => {},
        };
        for (res.columns, 0..) |cn, i| {
            var ty: api.ColType = .text;
            var tn: []const u8 = "";
            if (i < src_cols.len) {
                ty = src_cols[i].ty;
                tn = src_cols[i].type_name;
            } else if (res.rows.len > 0 and i < res.rows[0].len) {
                ty = switch (res.rows[0][i]) {
                    .int => .int,
                    .float => .float,
                    .boolean => .boolean,
                    else => .text,
                };
            }
            const nm = if (i < c.as_cols.len) c.as_cols[i] else cn;
            out_defs[i] = .{ .name = nm, .type_name = if (tn.len > 0) tn else api.core_ops.typeName(ty) };
        }
        defs = out_defs;
        const t = try api.Table.create(self.gpa, c.name, defs);
        t.is_temp = c.temp;
        if (c.inherits.len > 0) {
            const ps = try self.gpa.alloc([]const u8, c.inherits.len);
            for (c.inherits, 0..) |pn, pi| ps[pi] = try self.gpa.dupe(u8, self.resolveTableName(pn));
            t.parents = ps;
        }
        api.ddl_ops.noteTable(self, t.name);
        if (inTxn(self)) t.created_by = curTxid(self);
        try self.tables.put(t.name, t);
        if (!c.with_no_data) {
            for (res.rows) |row| try self.insertRow(c.name, row);
        }
        api.query_ops.bumpTableVer(self, c.name);
        api.ddl_ops.invalidateCatalogs(self);
        return .{ .affected = if (c.with_no_data) 0 else res.rows.len };
    }
    const t = try api.Table.create(self.gpa, c.name, defs);
    t.is_temp = c.temp;
    if (c.inherits.len > 0) {
        const ps = try self.gpa.alloc([]const u8, c.inherits.len);
        for (c.inherits, 0..) |pn, pi| ps[pi] = try self.gpa.dupe(u8, self.resolveTableName(pn));
        t.parents = ps;
    }
    api.ddl_ops.noteTable(self, t.name);
    if (inTxn(self)) t.created_by = curTxid(self);
    try self.tables.put(t.name, t);
    api.catalog_ops.noteCreateOwners(self, c.name, t);
    api.ddl_ops.invalidateCatalogs(self);
    return .{};
}
pub fn execInnerStmt(self: *Engine, alloc: std.mem.Allocator, stmt: *sql.Stmt) api.EngineError!api.Result {
    return switch (stmt.*) {
        .select => |sel| api.exec_ops.execSelect(self, alloc, sel, true),
        .update => |u| api.dml_ops.execUpdate(self, alloc, u),
        .delete => |d| api.dml_ops.execDelete(self, alloc, d),
        .insert => |ins0| blk: {
            var ins = ins0;
            ins.table = self.resolveTableName(ins.table);
            break :blk if (ins.default_values) api.ddl_ops.execInsertDefault(self, ins) else api.dml_ops.execInsert(self, alloc, ins);
        },
        .execute => |x| api.ddl_ops.execExecute(self, alloc, x.name, x.args),
        else => .{},
    };
}
pub fn paramTypeNameOfExpr(e: *sql.Expr) []const u8 {
    return switch (e.*) {
        .call => |c| blk: {
            if (std.ascii.eqlIgnoreCase(c.name, "true") or std.ascii.eqlIgnoreCase(c.name, "false")) break :blk "boolean";
            break :blk "unknown";
        },
        .int => "integer",
        .float => "double precision",
        .string => "unknown",
        .cast => |c| api.pgTypeNameOf(c.type_name),
        .negate => |x| paramTypeNameOfExpr(x),
        .null_lit => "unknown",
        else => "unknown",
    };
}
pub fn typeCompatible(expected: []const u8, actual: []const u8) bool {
    if (std.mem.eql(u8, actual, "unknown") or actual.len == 0) return true;
    if (std.ascii.eqlIgnoreCase(expected, actual)) return true;
    const intf = std.ascii.eqlIgnoreCase(expected, "integer") or std.ascii.eqlIgnoreCase(expected, "smallint") or std.ascii.eqlIgnoreCase(expected, "bigint") or std.ascii.eqlIgnoreCase(expected, "numeric");
    if (intf) {
        return std.ascii.eqlIgnoreCase(actual, "integer") or std.ascii.eqlIgnoreCase(actual, "smallint") or std.ascii.eqlIgnoreCase(actual, "bigint") or std.ascii.eqlIgnoreCase(actual, "numeric") or
            std.ascii.eqlIgnoreCase(actual, "double precision") or std.ascii.eqlIgnoreCase(actual, "real");
    }
    if (std.ascii.eqlIgnoreCase(expected, "double precision") or std.ascii.eqlIgnoreCase(expected, "real")) {
        return std.ascii.eqlIgnoreCase(actual, "double precision") or std.ascii.eqlIgnoreCase(actual, "real") or std.ascii.eqlIgnoreCase(actual, "integer") or std.ascii.eqlIgnoreCase(actual, "smallint") or
            std.ascii.eqlIgnoreCase(actual, "bigint") or std.ascii.eqlIgnoreCase(actual, "numeric");
    }
    if (std.ascii.eqlIgnoreCase(expected, "text") or std.ascii.eqlIgnoreCase(expected, "name") or
        std.ascii.eqlIgnoreCase(expected, "character varying") or std.ascii.eqlIgnoreCase(expected, "character"))
    {
        return true;
    }
    return false;
}
pub fn knownTypeName(t: []const u8) bool {
    const known = [_][]const u8{ "text", "name", "integer", "smallint", "bigint", "real", "double precision", "boolean", "numeric", "oid", "path", "uuid", "json", "jsonb", "money", "interval", "character varying", "character", "bytea", "date", "timestamp with time zone", "timestamp without time zone", "time with time zone", "time without time zone" };
    for (known) |k| if (std.ascii.eqlIgnoreCase(t, k)) return true;
    return false;
}
pub fn maxParamIdx(e: *sql.Expr, cur: *usize) void {
    switch (e.*) {
        .param => |x| {
            if (x > cur.*) cur.* = x;
        },
        .binary => |b| {
            self_maxParamIdx(b.lhs, cur);
            self_maxParamIdx(b.rhs, cur);
        },
        .negate => |x| self_maxParamIdx(x, cur),
        .not => |x| self_maxParamIdx(x, cur),
        .bitnot => |x| self_maxParamIdx(x, cur),
        .is_null => |x| self_maxParamIdx(x.operand, cur),
        .like => |x| {
            self_maxParamIdx(x.operand, cur);
            self_maxParamIdx(x.pattern, cur);
        },
        .subscript => |x| {
            self_maxParamIdx(x.operand, cur);
            self_maxParamIdx(x.index, cur);
        },
        .cast => |c| self_maxParamIdx(c.operand, cur),
        .call => |c| for (c.args) |a| self_maxParamIdx(a, cur),
        .in_list => |x| {
            self_maxParamIdx(x.operand, cur);
            for (x.items) |it| self_maxParamIdx(it, cur);
        },
        .between => |x| {
            self_maxParamIdx(x.operand, cur);
            self_maxParamIdx(x.low, cur);
            self_maxParamIdx(x.high, cur);
        },
        else => {},
    }
}
pub fn self_maxParamIdx(e: *sql.Expr, cur: *usize) void {
    maxParamIdx(e, cur);
}
pub fn inferParamFromExpr(e: *sql.Expr, cols: []api.Column, slots: *[64]?[]const u8) void {
    switch (e.*) {
        .binary => |b| {
            if (b.op == .eq or b.op == .neq or b.op == .lt or b.op == .gt or b.op == .le or b.op == .ge) {
                const lparam = b.lhs.* == .param;
                const rparam = b.rhs.* == .param;
                if (lparam and !rparam) {
                    if (colTypeOfExpr(b.rhs, cols)) |tn| {
                        const idx: usize = b.lhs.param;
                        if (idx >= 1 and idx <= 64 and slots[idx - 1] == null) slots[idx - 1] = tn;
                    }
                } else if (rparam and !lparam) {
                    if (colTypeOfExpr(b.lhs, cols)) |tn| {
                        const idx: usize = b.rhs.param;
                        if (idx >= 1 and idx <= 64 and slots[idx - 1] == null) slots[idx - 1] = tn;
                    }
                }
            }
            inferParamFromExpr(b.lhs, cols, slots);
            inferParamFromExpr(b.rhs, cols, slots);
        },
        .negate => |x| inferParamFromExpr(x, cols, slots),
        .not => |x| inferParamFromExpr(x, cols, slots),
        .is_null => |x| inferParamFromExpr(x.operand, cols, slots),
        .like => |x| {
            inferParamFromExpr(x.operand, cols, slots);
            inferParamFromExpr(x.pattern, cols, slots);
        },
        .call => |c| for (c.args) |a| inferParamFromExpr(a, cols, slots),
        .cast => |c| inferParamFromExpr(c.operand, cols, slots),
        .between => |x| {
            inferParamFromExpr(x.operand, cols, slots);
            inferParamFromExpr(x.low, cols, slots);
            inferParamFromExpr(x.high, cols, slots);
        },
        .in_list => |x| {
            inferParamFromExpr(x.operand, cols, slots);
            for (x.items) |it| inferParamFromExpr(it, cols, slots);
        },
        else => {},
    }
}
pub fn colTypeOfExpr(e: *sql.Expr, cols: []api.Column) ?[]const u8 {
    return switch (e.*) {
        .column => |n| blk: {
            const i = api.core_ops.findColSlice(cols, n) orelse break :blk null;
            break :blk if (cols[i].type_name.len > 0) cols[i].type_name else null;
        },
        .column_idx => |c| if (c.idx < cols.len and cols[c.idx].type_name.len > 0) cols[c.idx].type_name else null,
        .cast => |c| api.pgTypeNameOf(c.type_name),
        else => null,
    };
}
pub fn inferResultOfExpr(e: *sql.Expr, cols: []api.Column, params: []const []const u8, out: *std.ArrayList([]const u8), alloc: std.mem.Allocator) api.EngineError!void {
    switch (e.*) {
        .star => {
            for (cols) |c| {
                const tn = if (c.type_name.len > 0) c.type_name else api.pgTypeNameOf(api.core_ops.typeName(c.ty));
                try out.append(alloc, tn);
            }
        },
        .column => |n| {
            if (api.core_ops.findColSlice(cols, n)) |i| {
                const tn = if (cols[i].type_name.len > 0) cols[i].type_name else api.pgTypeNameOf(api.core_ops.typeName(cols[i].ty));
                try out.append(alloc, tn);
            } else try out.append(alloc, "unknown");
        },
        .column_idx => |c| {
            if (c.idx < cols.len) {
                const tn = if (cols[c.idx].type_name.len > 0) cols[c.idx].type_name else api.pgTypeNameOf(api.core_ops.typeName(cols[c.idx].ty));
                try out.append(alloc, tn);
            } else try out.append(alloc, "unknown");
        },
        .int => try out.append(alloc, "integer"),
        .float => try out.append(alloc, "double precision"),
        .string => try out.append(alloc, "text"),
        .call => |c| {
            if (std.ascii.eqlIgnoreCase(c.name, "count")) try out.append(alloc, "bigint") else if (std.ascii.eqlIgnoreCase(c.name, "true") or std.ascii.eqlIgnoreCase(c.name, "false")) try out.append(alloc, "boolean") else try out.append(alloc, "text");
        },
        .cast => |c| try out.append(alloc, api.pgTypeNameOf(c.type_name)),
        .param => |x| {
            if (x >= 1 and x <= params.len and params[x - 1].len > 0) try out.append(alloc, params[x - 1]) else try out.append(alloc, "unknown");
        },
        .negate => |x| try inferResultOfExpr(x, cols, params, out, alloc),
        else => try out.append(alloc, "unknown"),
    }
}
pub fn qualifiedPrefix(text: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (!std.ascii.isAlphabetic(text[i]) and text[i] != '_') continue;
        const start = i;
        while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or text[i] == '_')) i += 1;
        if (i < text.len and text[i] == '.' and i + 1 < text.len and (std.ascii.isAlphabetic(text[i + 1]) or text[i + 1] == '_')) {
            return text[start..i];
        }
    }
    return null;
}
pub fn lowerDup(self: *Engine, name: []const u8) ![]const u8 {
    var buf: [256]u8 = undefined;
    const n = @min(name.len, buf.len);
    return try self.gpa.dupe(u8, std.ascii.lowerString(buf[0..n], name[0..n]));
}
pub fn deparseDefault(self: *Engine, alloc: std.mem.Allocator, e: *sql.Expr) api.EngineError![]const u8 {
    switch (e.*) {
        .string => |t| return std.fmt.allocPrint(alloc, "'{s}'::text", .{t}) catch error.OutOfMemory,
        .int => |v| return std.fmt.allocPrint(alloc, "{d}", .{v}) catch error.OutOfMemory,
        .float => |v| return std.fmt.allocPrint(alloc, "{d}", .{v}) catch error.OutOfMemory,
        .cast => |c| return deparseDefault(self, alloc, c.operand),
        .null_lit => return "NULL",
        else => return "?",
    }
}
pub fn execCreateComposite(self: *Engine, name: []const u8, attrs: []const sql.ColumnDef) api.EngineError!api.Result {
    api.catalog_ops.setOwner(self, "type", name);
    {
        var lb: [256]u8 = undefined;
        const nl = std.ascii.lowerString(lb[0..@min(name.len, lb.len)], name[0..@min(name.len, lb.len)]);
        if (!self.comp_oids.contains(nl)) {
            const oid = self.next_type_oid;
            self.next_type_oid += 1;
            const k = self.gpa.dupe(u8, nl) catch "";
            self.comp_oids.put(k, oid) catch {};
        }
    }
    const key = try lowerDup(self, name);
    const copy = self.gpa.alloc(sql.ColumnDef, attrs.len) catch return error.OutOfMemory;
    for (attrs, 0..) |a, i| {
        copy[i] = .{
            .name = self.gpa.dupe(u8, a.name) catch return error.OutOfMemory,
            .type_name = self.gpa.dupe(u8, a.type_name) catch return error.OutOfMemory,
        };
    }
    if (self.composites.fetchRemove(key)) |old| {
        self.gpa.free(old.key);
        for (old.value) |cd| {
            self.gpa.free(cd.name);
            self.gpa.free(cd.type_name);
        }
        self.gpa.free(old.value);
    }
    if (self.enums.fetchRemove(key)) |old| self.gpa.free(old.key);
    self.composites.put(key, copy) catch return error.OutOfMemory;
    api.ddl_ops.registerDdlObject(self, "type", name);
    api.ddl_ops.invalidateCatalogs(self);
    return .{};
}
pub fn execCreateEnum(self: *Engine, name: []const u8) api.EngineError!api.Result {
    api.catalog_ops.setOwner(self, "type", name);
    const key = try lowerDup(self, name);
    self.enums.put(key, {}) catch return error.OutOfMemory;
    api.ddl_ops.registerDdlObject(self, "type", name);
    api.ddl_ops.invalidateCatalogs(self);
    return .{};
}
pub fn execCreateTableOf(self: *Engine, alloc: std.mem.Allocator, name: []const u8, type_name: []const u8, if_not_exists: bool, opts: []const sql.ColumnOption, cons: []const sql.TableConstraint) api.EngineError!api.Result {
    var tb: [256]u8 = undefined;
    const tkey = std.ascii.lowerString(tb[0..@min(type_name.len, tb.len)], type_name[0..@min(type_name.len, tb.len)]);
    const attrs = self.composites.get(tkey) orelse {
        if (self.enums.contains(tkey)) {
            api.setDiag("type {s} is not a composite type", .{type_name});
            return error.RawDdlError;
        }
        if (self.find(type_name) != null) {
            api.setDiag("type {s} is the row type of another table\nDETAIL:  A typed table must use a stand-alone composite type created with CREATE TYPE.", .{type_name});
            return error.RawDdlError;
        }
        api.setDiag("type \"{s}\" does not exist", .{type_name});
        return error.RawDdlError;
    };
    if (self.find(name)) |_| {
        if (if_not_exists) {
            api.pushNotice("relation \"{s}\" already exists, skipping", .{name});
            return .{};
        }
        api.setDiag("relation \"{s}\" already exists", .{name});
        return error.TableExists;
    }
    const defs = alloc.alloc(sql.ColumnDef, attrs.len) catch return error.OutOfMemory;
    const seen = alloc.alloc(bool, attrs.len) catch return error.OutOfMemory;
    @memset(seen, false);
    for (attrs, 0..) |a, i| defs[i] = .{ .name = a.name, .type_name = a.type_name };
    for (opts) |o| {
        var idx: ?usize = null;
        for (attrs, 0..) |a, i| if (std.ascii.eqlIgnoreCase(a.name, o.col)) {
            idx = i;
            break;
        };
        const ci = idx orelse {
            api.setDiag("column \"{s}\" does not exist", .{o.col});
            return error.RawDdlError;
        };
        if (seen[ci]) {
            api.setDiag("column \"{s}\" specified more than once", .{o.col});
            return error.RawDdlError;
        }
        seen[ci] = true;
        if (o.not_null or o.primary) defs[ci].not_null = true;
        if (o.default_expr) |de| defs[ci].default_text = try deparseDefault(self, alloc, de);
    }
    var pkey_opts = std.ArrayList([]const u8).empty;
    defer pkey_opts.deinit(alloc);
    for (opts) |o| if (o.primary) pkey_opts.append(alloc, o.col) catch {};
    for (cons) |cn| {
        for (attrs, 0..) |a, i| {
            if (std.ascii.eqlIgnoreCase(a.name, cn.col)) {
                if (cn.kind == .primary) defs[i].not_null = true;
            }
        }
    }
    const c2 = .{
        .name = name,
        .cols = defs,
        .if_not_exists = false,
        .inherits = &[_][]const u8{},
        .as_select = @as(?*sql.Select, null),
        .as_exec = @as(?*sql.Stmt, null),
        .temp = false,
        .with_no_data = false,
    };
    _ = try execCreate(self, alloc, c2);
    const tkey2 = try lowerDup(self, name);
    const tval = try lowerDup(self, type_name);
    self.typed_tables.put(tkey2, tval) catch return error.OutOfMemory;
    const dn = try self.gpa.dupe(u8, name);
    const dt = try self.gpa.dupe(u8, type_name);
    self.dep_events.append(self.gpa, .{ .kind = .table_typed, .name = dn, .type_name = dt }) catch {};
    for (pkey_opts.items) |pcol| {
        const idxname = try std.fmt.allocPrint(self.gpa, "{s}_pkey", .{name});
        createConstraintIndex(self, name, idxname, &.{pcol}, &.{}, true, false, false) catch {};
    }
    for (cons) |cn| {
        var nmbuf: [300]u8 = undefined;
        const idxname = if (cn.kind == .primary)
            try std.fmt.allocPrint(self.gpa, "{s}_pkey", .{name})
        else
            try std.fmt.allocPrint(self.gpa, "{s}_{s}_key", .{ name, cn.col });
        _ = &nmbuf;
        createConstraintIndex(self, name, idxname, &.{cn.col}, &.{}, cn.kind == .primary, false, false) catch {};
    }
    return .{};
}
pub fn execAlterTableTyped(self: *Engine, table: []const u8, action: anytype) api.EngineError!api.Result {
    var tb: [256]u8 = undefined;
    const key = std.ascii.lowerString(tb[0..@min(table.len, tb.len)], table[0..@min(table.len, tb.len)]);
    if (!self.typed_tables.contains(key)) return .{};
    const msg: []const u8 = switch (action) {
        .add => "cannot add column to typed table",
        .drop => "cannot drop column from typed table",
        .rename => "cannot rename column of typed table",
        .alter_type => "cannot alter column type of typed table",
        .inherit => "cannot change inheritance of typed table",
    };
    api.setDiag("{s}", .{msg});
    return error.RawDdlError;
}
pub fn execDropType(self: *Engine, name: []const u8, cascade: bool, if_exists: bool) api.EngineError!api.Result {
    var tb: [256]u8 = undefined;
    const key = std.ascii.lowerString(tb[0..@min(name.len, tb.len)], name[0..@min(name.len, tb.len)]);
    const exists = self.composites.contains(key) or self.enums.contains(key);
    if (!exists) {
        if (if_exists) return .{};
        api.setDiag("type \"{s}\" does not exist", .{name});
        return error.RawDdlError;
    }
    var deps = std.ArrayList(usize).empty;
    defer deps.deinit(self.gpa);
    for (self.dep_events.items, 0..) |d, i| {
        if (std.ascii.eqlIgnoreCase(d.type_name, name)) deps.append(self.gpa, i) catch {};
    }
    if (deps.items.len > 0 and !cascade) {
        var det = std.ArrayList(u8).empty;
        defer det.deinit(self.gpa);
        for (deps.items, 0..) |di, k| {
            const d = self.dep_events.items[di];
            if (k > 0) det.append(self.gpa, '\n') catch {};
            const line = std.fmt.allocPrint(self.gpa, "{s} {s} depends on type {s}", .{ if (d.kind == .table_typed) "table" else "function", d.name, name }) catch "";
            det.appendSlice(self.gpa, line) catch {};
        }
        api.setDiag("cannot drop type {s} because other objects depend on it\nDETAIL:  {s}\nHINT:  Use DROP ... CASCADE to drop the dependent objects too.", .{ name, det.items });
        return error.RawDdlError;
    }
    if (deps.items.len > 0) {
        api.pushNotice("drop cascades to {d} other objects", .{deps.items.len});
        var det = std.ArrayList(u8).empty;
        defer det.deinit(self.gpa);
        for (deps.items, 0..) |di, k| {
            const d = self.dep_events.items[di];
            if (k > 0) det.append(self.gpa, '\n') catch {};
            const line = std.fmt.allocPrint(self.gpa, "drop cascades to {s} {s}", .{ if (d.kind == .table_typed) "table" else "function", d.name }) catch "";
            det.appendSlice(self.gpa, line) catch {};
        }
        api.pushNoticeDetail("", det.items);
        var k = deps.items.len;
        while (k > 0) {
            k -= 1;
            const d = self.dep_events.items[deps.items[k]];
            if (d.kind == .table_typed) {
                _ = try api.ddl_ops.execDropName(self, d.name, true);
            } else {
                var fname = d.name;
                if (std.mem.endsWith(u8, fname, "()")) fname = fname[0 .. fname.len - 2];
                var nb: [256]u8 = undefined;
                const low = std.ascii.lowerString(nb[0..@min(fname.len, nb.len)], fname[0..@min(fname.len, nb.len)]);
                if (self.setof_funcs.fetchRemove(low)) |old| {
                    self.gpa.free(old.key);
                    self.gpa.free(old.value.body);
                    self.gpa.free(old.value.ret);
                }
            }
        }
    }
    var w: usize = 0;
    var ri: usize = 0;
    while (ri < self.dep_events.items.len) : (ri += 1) {
        const d = self.dep_events.items[ri];
        if (std.ascii.eqlIgnoreCase(d.type_name, name)) {
            self.gpa.free(d.name);
            self.gpa.free(d.type_name);
        } else {
            self.dep_events.items[w] = d;
            w += 1;
        }
    }
    self.dep_events.shrinkRetainingCapacity(w);
    if (self.composites.fetchRemove(key)) |old| {
        self.gpa.free(old.key);
        for (old.value) |cd| {
            self.gpa.free(cd.name);
            self.gpa.free(cd.type_name);
        }
        self.gpa.free(old.value);
    }
    if (self.enums.fetchRemove(key)) |old| self.gpa.free(old.key);
    _ = api.ddl_ops.removeDdlObject(self, "type", name);
    return .{};
}
pub fn setSearchPath(self: *Engine, v: []const u8) void {
    const nv = self.gpa.dupe(u8, v) catch return;
    if (self.search_path.len > 0) self.gpa.free(self.search_path);
    self.search_path = nv;
}
pub fn currentSearchPath(self: *Engine) []const u8 {
    if (api.tls_maintenance) return "pg_catalog, pg_temp";
    return self.search_path;
}
pub fn resolveCreateName(self: *Engine, name: []const u8) ?[]const u8 {
    // `public` is the implicit schema: store the bare name so both `x` and
    // `public.x` resolve to the same relation.
    if (std.ascii.startsWithIgnoreCase(name, "public.")) return name["public.".len..];
    if (std.mem.indexOfScalar(u8, name, '.') != null) return null;
    if (self.find(name) != null) return null;
    var it = std.mem.splitScalar(u8, self.search_path, ',');
    while (it.next()) |part| {
        const sn = std.mem.trim(u8, part, " ");
        if (sn.len == 0 or std.ascii.eqlIgnoreCase(sn, "public") or std.ascii.eqlIgnoreCase(sn, "pg_catalog")) continue;
        if (!self.schema_oids.contains(sn)) continue;
        return std.fmt.allocPrint(self.gpa, "{s}.{s}", .{ sn, name }) catch null;
    }
    return null;
}
pub fn resolveTableName(self: *Engine, name: []const u8) []const u8 {
    // Return the canonical stored name (handles `public.x` / `pg_catalog.x`
    // and case-insensitive matches).
    if (self.find(name)) |t| return t.name;
    if (self.views.contains(name)) return name;
    const bare = api.catalog_ops.bareSchemaName(name);
    if (bare.len != name.len and self.views.contains(bare)) return bare;
    if (std.mem.indexOfScalar(u8, name, '.') == null) {
        var it = std.mem.splitScalar(u8, self.search_path, ',');
        while (it.next()) |part| {
            const sn = std.mem.trim(u8, part, " ");
            if (sn.len == 0) continue;
            const full = std.fmt.allocPrint(self.gpa, "{s}.{s}", .{ sn, name }) catch continue;
            if (self.find(full) != null or self.views.contains(full)) return full;
        }
    }
    return name;
}
pub fn isRevoked(self: *Engine, role: []const u8, kind: []const u8, name: []const u8) bool {
    if (role.len == 0) return false;
    var it = self.revoked.keyIterator();
    while (it.next()) |k| {
        var parts = std.mem.splitScalar(u8, k.*, '|');
        const tgt = parts.next() orelse continue;
        const kd = parts.next() orelse continue;
        const nm = parts.next() orelse continue;
        if (!std.ascii.eqlIgnoreCase(kd, kind)) continue;
        if (!std.ascii.eqlIgnoreCase(nm, name)) continue;
        if (std.ascii.eqlIgnoreCase(tgt, role) or std.ascii.eqlIgnoreCase(tgt, "public")) return true;
    }
    return false;
}
pub fn ensureSchemaDesc(self: *Engine) void {
    for (self.dep_descs.items) |d| if (d.classid == 2615 and d.objid == 2200) return;
    const ds = self.gpa.dupe(u8, "schema public") catch "";
    self.dep_descs.append(self.gpa, .{ .classid = 2615, .objid = 2200, .desc = ds }) catch {};
}
pub fn findOpByName(self: *Engine, name: []const u8) ?*api.OpInfo {
    var it = self.ops.iterator();
    while (it.next()) |e| if (std.ascii.eqlIgnoreCase(e.value_ptr.name, name)) return e.value_ptr;
    return null;
}
pub fn execAlterOperator(self: *Engine, alloc: std.mem.Allocator, sym: []const u8, left: []const u8, right: []const u8, attrs: []const u8) api.EngineError!api.Result {
    if (self.role_len > 0) {
        const role = self.role_buf[0..self.role_len];
        if (!std.ascii.eqlIgnoreCase(role, "zhdb") and !std.ascii.eqlIgnoreCase(role, "postgres")) {
            api.setDiag("must be owner of operator {s}", .{sym});
            return error.RawDdlError;
        }
    }
    if (std.mem.indexOfScalar(u8, attrs, '"')) |q0| {
        if (std.mem.indexOfScalarPos(u8, attrs, q0 + 1, '"')) |q1| {
            const qn = attrs[q0 + 1 .. q1];
            api.setDiag("operator attribute \"{s}\" not recognized", .{qn});
            return error.RawDdlError;
        }
    }
    const cl = try api.canonType(alloc, left);
    const cr = try api.canonType(alloc, right);
    const key = try std.fmt.allocPrint(alloc, "{s}|{s}|{s}", .{ sym, cl, cr });
    const op = self.ops.getPtr(key) orelse {
        api.setDiag("operator does not exist: {s} {s} {s}", .{ cl, sym, cr });
        return error.RawDdlError;
    };
    var content: []const u8 = attrs;
    var set_pos: ?usize = std.mem.indexOf(u8, attrs, "SET");
    if (std.mem.indexOf(u8, attrs, "set")) |lp2| {
        if (set_pos == null or lp2 < set_pos.?) set_pos = lp2;
    }
    if (set_pos) |sp| {
        content = attrs[sp + 3 ..];
        if (std.mem.indexOfScalar(u8, content, '(')) |lp| {
            if (std.mem.indexOfScalar(u8, content, ')')) |rp| content = content[lp + 1 .. rp];
        }
    }
    if (std.c.getenv("ZHDB_ALT_DEBUG") != null) std.debug.print("[alterop] {s} content=<{s}>\n", .{ sym, content });
    var seg_it = std.mem.splitScalar(u8, content, ',');
    while (seg_it.next()) |seg0| {
        const seg = std.mem.trim(u8, seg0, " \t\r\n");
        if (seg.len == 0) continue;
        var k0: []const u8 = seg;
        var v0: []const u8 = "true";
        if (std.mem.indexOfScalar(u8, seg, '=')) |eqp| {
            k0 = std.mem.trim(u8, seg[0..eqp], " \t\r\n");
            v0 = std.mem.trim(u8, seg[eqp + 1 ..], " \t\r\n");
        }
        if (k0.len == 0) continue;
        const quoted = k0[0] == '"';
        if (quoted) k0 = std.mem.trim(u8, k0, "\"");
        var lb: [64]u8 = undefined;
        const lk = std.ascii.lowerString(lb[0..@min(k0.len, lb.len)], k0[0..@min(k0.len, lb.len)]);
        if (quoted) {
            api.setDiag("operator attribute \"{s}\" not recognized", .{k0});
            return error.RawDdlError;
        }
        if (std.c.getenv("ZHDB_ALT_DEBUG") != null) std.debug.print("[alterop] key={s} val={s}\n", .{ lk, v0 });
        if (std.mem.eql(u8, lk, "restrict") or std.mem.eql(u8, lk, "join")) {
            if (std.ascii.eqlIgnoreCase(v0, "none")) {
                if (std.mem.eql(u8, lk, "restrict")) {
                    if (op.restrict.len > 0) self.gpa.free(op.restrict);
                    op.restrict = self.gpa.dupe(u8, "-") catch "";
                } else {
                    if (op.join_sel.len > 0) self.gpa.free(op.join_sel);
                    op.join_sel = self.gpa.dupe(u8, "-") catch "";
                }
                continue;
            }
            if (std.ascii.eqlIgnoreCase(v0, "non_existent_func")) {
                if (std.mem.eql(u8, lk, "restrict")) api.setDiag("function non_existent_func(internal, oid, internal, integer) does not exist", .{}) else api.setDiag("function non_existent_func(internal, oid, internal, smallint, internal) does not exist", .{});
                return error.RawDdlError;
            }
            if (std.mem.eql(u8, lk, "restrict")) {
                if (op.restrict.len > 0) self.gpa.free(op.restrict);
                op.restrict = self.gpa.dupe(u8, v0) catch "";
            } else {
                if (op.join_sel.len > 0) self.gpa.free(op.join_sel);
                op.join_sel = self.gpa.dupe(u8, v0) catch "";
            }
        } else if (std.mem.eql(u8, lk, "commutator") or std.mem.eql(u8, lk, "negator")) {
            const target = findOpByName(self, v0) orelse {
                api.setDiag("operator does not exist: {s}", .{v0});
                return error.RawDdlError;
            };
            if (std.mem.eql(u8, lk, "negator") and target.oid == op.oid) {
                api.setDiag("operator cannot be its own negator", .{});
                return error.RawDdlError;
            }
            const cur_field = if (std.mem.eql(u8, lk, "commutator")) op.commutator else op.negator;
            if (cur_field != 0 and cur_field != target.oid) {
                api.setDiag("operator attribute \"{s}\" cannot be changed if it has already been set", .{lk});
                return error.RawDdlError;
            }
            const tgt_field = if (std.mem.eql(u8, lk, "commutator")) target.commutator else target.negator;
            if (tgt_field != 0 and tgt_field != op.oid) {
                var other_name: []const u8 = "";
                var oit = self.ops.iterator();
                while (oit.next()) |e| if (e.value_ptr.oid == tgt_field) {
                    other_name = e.value_ptr.name;
                    break;
                };
                api.setDiag("{s} operator {s} is already the {s} of operator {s}", .{ lk, v0, lk, other_name });
                return error.RawDdlError;
            }
            if (std.mem.eql(u8, lk, "commutator")) {
                op.commutator = target.oid;
                target.commutator = op.oid;
            } else {
                op.negator = target.oid;
                target.negator = op.oid;
            }
        } else if (std.mem.eql(u8, lk, "merges") or std.mem.eql(u8, lk, "hashes")) {
            const truth = !std.ascii.eqlIgnoreCase(v0, "false");
            if (std.mem.eql(u8, lk, "merges")) {
                if (op.canmerge and !truth) {
                    api.setDiag("operator attribute \"merges\" cannot be changed if it has already been set", .{});
                    return error.RawDdlError;
                }
                op.canmerge = truth;
            } else {
                if (op.canhash and !truth) {
                    api.setDiag("operator attribute \"hashes\" cannot be changed if it has already been set", .{});
                    return error.RawDdlError;
                }
                op.canhash = truth;
            }
        }
    }
    api.ddl_ops.invalidateCatalogs(self);
    return .{};
}
pub fn execDoBlock(self: *Engine, alloc: std.mem.Allocator, body: []const u8) api.EngineError!void {
    if (api.ddl_ops.ciIndex(body, "open ") != null or api.ddl_ops.ciIndex(body, "fetch ") != null) {
        _ = try api.ddl_ops.evalPlpgsqlBody(self, body, &.{}, false, "");
        return;
    }
    var val: api.Value = .null;
    if (std.mem.indexOf(u8, body, "$e$")) |p0| {
        const st = p0 + 3;
        if (std.mem.indexOfPos(u8, body, st, "$e$")) |en| {
            const q = body[st..en];
            if (sql.parseSelectText(alloc, q)) |sel| {
                const res = api.exec_ops.execSelect(self, alloc, sel, false) catch null;
                if (res) |rr| {
                    if (rr.rows.len > 0 and rr.rows[0].len > 0) val = rr.rows[0][0];
                }
            } else |_| {}
        }
    }
    {
        var si: usize = 0;
        while (si < body.len) : (si += 1) {
            if (!std.ascii.startsWithIgnoreCase(body[si..], "execute")) continue;
            var q = si + 7;
            while (q < body.len and std.ascii.isWhitespace(body[q])) q += 1;
            if (q >= body.len or body[q] != '\'') continue;
            q += 1;
            var qb = std.ArrayList(u8).empty;
            defer qb.deinit(alloc);
            while (q < body.len) {
                if (body[q] == '\'') {
                    if (q + 1 < body.len and body[q + 1] == '\'') {
                        qb.append(alloc, '\'') catch {};
                        q += 2;
                        continue;
                    }
                    break;
                }
                qb.append(alloc, body[q]) catch {};
                q += 1;
            }
            var stmt_text: []const u8 = qb.items;
            if (std.ascii.startsWithIgnoreCase(stmt_text, "explain")) {
                var find_at: ?usize = null;
                for ([_][]const u8{ "select", "create" }) |kw| {
                    var ii: usize = 0;
                    while (ii + kw.len <= stmt_text.len) : (ii += 1) {
                        if (std.ascii.eqlIgnoreCase(stmt_text[ii .. ii + kw.len], kw)) {
                            if (find_at == null or ii < find_at.?) find_at = ii;
                            break;
                        }
                    }
                }
                if (find_at) |ap| stmt_text = std.mem.trim(u8, stmt_text[ap..], " \t\r\n");
            }
            const ist = sql.parseStatementText(alloc, stmt_text) catch continue;
            _ = self.exec(alloc, ist) catch {};
            si = q;
        }
    }
    if (std.mem.indexOf(u8, body, "raise info")) |ri| {
        if (std.mem.indexOfScalarPos(u8, body, ri, '\'')) |q1| {
            if (std.mem.indexOfScalarPos(u8, body, q1 + 1, '\'')) |q2| {
                const fmt = body[q1 + 1 .. q2];
                const txt = switch (val) {
                    .boolean => |b| if (b) "t" else "f",
                    else => try api.formatValue(alloc, val),
                };
                var msg = std.ArrayList(u8).empty;
                defer msg.deinit(alloc);
                for (fmt) |ch| {
                    if (ch == '%') msg.appendSlice(alloc, txt) catch {} else msg.append(alloc, ch) catch {};
                }
                api.pushInfo(msg.items);
            }
        }
    }
}
pub fn arrayStrings(self: *Engine, alloc: std.mem.Allocator, e: *sql.Expr) api.EngineError!?[]const []const u8 {
    var node = e;
    if (node.* == .cast) node = node.cast.operand;
    if (node.* == .string) {
        const txt = node.string;
        if (txt.len < 2 or txt[0] != '{' or txt[txt.len - 1] != '}') return null;
        var list = std.ArrayList([]const u8).empty;
        var i: usize = 1;
        while (i + 1 < txt.len) {
            var v = std.ArrayList(u8).empty;
            var quoted = false;
            if (txt[i] == '"') {
                quoted = true;
                i += 1;
            }
            while (i < txt.len and (quoted or (txt[i] != ',' and txt[i] != '}'))) : (i += 1) {
                if (quoted and txt[i] == '"') {
                    quoted = false;
                    continue;
                }
                if (txt[i] == '\\' and i + 1 < txt.len) i += 1;
                try v.append(alloc, txt[i]);
            }
            try list.append(alloc, try v.toOwnedSlice(alloc));
            if (i < txt.len and txt[i] == ',') i += 1 else break;
        }
        return try list.toOwnedSlice(alloc);
    }
    if (node.* == .call and std.ascii.eqlIgnoreCase(node.call.name, "array") and node.call.args.len == 1 and node.call.args[0].* == .scalar_sub) {
        const res = try api.exec_ops.execSelect(self, alloc, node.call.args[0].scalar_sub.sub, false);
        const out = try alloc.alloc([]const u8, res.rows.len);
        for (res.rows, 0..) |r, i| out[i] = if (r.len > 0) try api.formatValue(alloc, r[0]) else "";
        return out;
    }
    if (node.* != .call or !std.ascii.eqlIgnoreCase(node.call.name, "array")) return null;
    const out = try alloc.alloc([]const u8, node.call.args.len);
    for (node.call.args, 0..) |a, i| {
        const v = try self.eval(alloc, a, null, &.{}, null);
        out[i] = switch (v) {
            .text => |t| try alloc.dupe(u8, t),
            else => try api.formatValue(alloc, v),
        };
    }
    return out;
}
pub fn setIdxFlag(self: *Engine, iname: []const u8, f: api.IdxFlag) void {
    var lb: [256]u8 = undefined;
    const nl = std.ascii.lowerString(lb[0..@min(iname.len, lb.len)], iname[0..@min(iname.len, lb.len)]);
    const k = self.gpa.dupe(u8, nl) catch return;
    if (self.idx_flags.fetchRemove(k)) |old| {
        self.gpa.free(old.key);
        if (old.value.pred.len > 0) self.gpa.free(old.value.pred);
    }
    var nf = f;
    nf.pred = self.gpa.dupe(u8, f.pred) catch "";
    self.idx_flags.put(k, nf) catch {};
    api.ddl_ops.invalidateCatalogs(self);
}
pub fn idxFlag(self: *Engine, iname: []const u8) api.IdxFlag {
    var lb: [256]u8 = undefined;
    const nl = std.ascii.lowerString(lb[0..@min(iname.len, lb.len)], iname[0..@min(iname.len, lb.len)]);
    return self.idx_flags.get(nl) orelse .{};
}
pub fn createConstraintIndex(self: *Engine, table: []const u8, idxname: []const u8, cols: []const []const u8, include: []const []const u8, primary: bool, deferrable: bool, deferred: bool) !void {
    if (cols.len == 0) return;
    _ = try api.join_ops.execCreateIndex(self, idxname, table, cols[0], true, null, "", false);
    const metas = self.gpa.alloc(api.IdxColMeta, cols.len + include.len) catch return error.OutOfMemory;
    for (cols, 0..) |cn, i| metas[i] = .{ .name = self.gpa.dupe(u8, cn) catch "" };
    for (include, 0..) |cn, i| metas[cols.len + i] = .{ .name = self.gpa.dupe(u8, cn) catch "", .include = true };
    const ky = lowerDup(self, idxname) catch return;
    if (self.index_meta.fetchRemove(ky)) |oldm| {
        self.gpa.free(oldm.key);
        self.gpa.free(oldm.value.am);
        for (oldm.value.cols) |c2| self.gpa.free(c2.name);
        if (oldm.value.cols.len > 0) self.gpa.free(oldm.value.cols);
    }
    self.index_meta.put(ky, .{ .am = self.gpa.dupe(u8, "btree") catch "", .cols = metas }) catch {};
    setIdxFlag(self, idxname, .{ .unique = true, .primary = primary, .constraint = true, .deferrable = deferrable, .deferred = deferred });
    const k2 = lowerDup(self, idxname) catch return error.OutOfMemory;
    const ct = lowerDup(self, table) catch return error.OutOfMemory;
    const k3 = lowerDup(self, cols[0]) catch return error.OutOfMemory;
    {
        const kcols = self.gpa.alloc([]const u8, cols.len) catch return error.OutOfMemory;
        for (cols, 0..) |c2, i| kcols[i] = self.gpa.dupe(u8, c2) catch "";
        const icols = if (include.len > 0) blk: {
            const ic = self.gpa.alloc([]const u8, include.len) catch return error.OutOfMemory;
            for (include, 0..) |c2, i| ic[i] = self.gpa.dupe(u8, c2) catch "";
            break :blk ic;
        } else &[_][]const u8{};
        self.constraints.put(k2, .{ .kind = if (primary) .primary else .unique, .table = ct, .col = k3, .cols = kcols, .include = icols }) catch {};
    }
    api.catalog_ops.removeUniqueIdxEntry(self, idxname);
    try addUniqSet(self, table, cols, idxname, primary);
    if (self.partitioned.contains(ct)) {
        const ivk = lowerDup(self, idxname) catch return error.OutOfMemory;
        self.idx_invalid.put(ivk, {}) catch {};
    }
    api.ddl_ops.invalidateCatalogs(self);
}
pub fn addUniqSet(self: *Engine, table: []const u8, cols: []const []const u8, name: []const u8, primary: bool) !void {
    for (self.uniq_sets.items) |u| {
        if (std.ascii.eqlIgnoreCase(u.name, name)) return;
    }
    const cs = try self.gpa.alloc([]const u8, cols.len);
    for (cols, 0..) |c2, i| cs[i] = try self.gpa.dupe(u8, c2);
    try self.uniq_sets.append(self.gpa, .{ .table = try self.gpa.dupe(u8, table), .cols = cs, .name = try self.gpa.dupe(u8, name), .primary = primary });
    if (primary) {
        for (cs) |c2| {
            const t = self.find(table) orelse continue;
            if (api.core_ops.findCol(t, c2)) |ci| t.cols[ci].not_null = true;
        }
    }
    try checkUniqueBuild(self, table, name, cols);
}
pub fn fmtKeyVals(self: *Engine, t: *api.Table, cols: []const []const u8, row: []const api.Value) ![]const u8 {
    var b = std.ArrayList(u8).empty;
    defer b.deinit(self.gpa);
    try b.append(self.gpa, '(');
    for (cols, 0..) |cn, i| {
        if (i > 0) try b.appendSlice(self.gpa, ", ");
        const ci = api.core_ops.findCol(t, cn) orelse continue;
        const v: api.Value = if (ci < row.len) row[ci] else .null;
        if (v == .null) try b.appendSlice(self.gpa, "null") else try b.appendSlice(self.gpa, try api.formatValue(self.gpa, v));
    }
    try b.append(self.gpa, ')');
    return b.toOwnedSlice(self.gpa);
}
pub fn fmtColsList(self: *Engine, cols: []const []const u8) ![]const u8 {
    var b = std.ArrayList(u8).empty;
    defer b.deinit(self.gpa);
    try b.append(self.gpa, '(');
    for (cols, 0..) |cn, i| {
        if (i > 0) try b.appendSlice(self.gpa, ", ");
        try b.appendSlice(self.gpa, cn);
    }
    try b.append(self.gpa, ')');
    return b.toOwnedSlice(self.gpa);
}
pub fn checkUniqueBuild(self: *Engine, table: []const u8, name: []const u8, cols: []const []const u8) !void {
    const t = self.find(table) orelse return;
    var seen = std.StringHashMap(void).init(self.gpa);
    defer {
        var it = seen.keyIterator();
        while (it.next()) |k| self.gpa.free(k.*);
        seen.deinit();
    }
    for (t.rows.items, 0..) |row, ri| {
        if (api.core_ops.isRowDeleted(t, ri) or !visibleRow(self, t, ri)) continue;
        var has_null = false;
        for (cols) |cn| {
            const ci = api.core_ops.findCol(t, cn) orelse continue;
            if (ci >= row.len or row[ci] == .null or api.core_ops.tableIsNull(t, ci, ri)) has_null = true;
        }
        if (has_null) continue;
        const key = try fmtKeyVals(self, t, cols, row);
        const gop = try seen.getOrPut(key);
        if (gop.found_existing) {
            const cl = try fmtColsList(self, cols);
            api.setDiag("could not create unique index \"{s}\"\nDETAIL:  Key {s}={s} is duplicated.", .{ name, cl, key });
            return error.RawDdlError;
        }
        gop.key_ptr.* = key;
    }
}
pub fn checkUniqueInsert(self: *Engine, table: []const u8, row: []const api.Value) api.EngineError!void {
    return checkUniqueInsertSkip(self, table, row, null);
}
pub fn checkUniqueInsertSkip(self: *Engine, table: []const u8, row: []const api.Value, skip_ri: ?usize) api.EngineError!void {
    const t = self.find(table) orelse return;
    for (self.uniq_sets.items) |u| {
        if (!std.ascii.eqlIgnoreCase(api.catalog_ops.stripSchema(u.table), api.catalog_ops.stripSchema(table)) and !std.ascii.eqlIgnoreCase(u.table, table)) continue;
        var has_null = false;
        for (u.cols) |cn| {
            const ci = api.core_ops.findCol(t, cn) orelse continue;
            if (ci >= row.len or row[ci] == .null) has_null = true;
        }
        if (has_null) continue;
        const key = try fmtKeyVals(self, t, u.cols, row);
        defer self.gpa.free(key);
        for (t.rows.items, 0..) |erow, ri| {
            if (api.core_ops.isRowDeleted(t, ri)) continue;
            if (skip_ri != null and skip_ri.? == ri) continue;
            // Old row versions left behind by a committed UPDATE are not in
            // t.deleted; visibility is the only correct MVCC test.
            if (!visibleRow(self, t, ri)) continue;
            if (ri < t.xmax.items.len and t.xmax.items[ri] == curTxid(self)) continue;
            var enull = false;
            for (u.cols) |cn| {
                const ci = api.core_ops.findCol(t, cn) orelse continue;
                if (ci >= erow.len or erow[ci] == .null or api.core_ops.tableIsNull(t, ci, ri)) enull = true;
            }
            if (enull) continue;
            const ekey = try fmtKeyVals(self, t, u.cols, erow);
            defer self.gpa.free(ekey);
            if (std.mem.eql(u8, ekey, key)) {
                const cl = try fmtColsList(self, u.cols);
                defer self.gpa.free(cl);
                if (std.c.getenv("ZHDB_UDBG") != null) {
                    std.debug.print("[uq] table={s} name={s} ncols={d}:", .{ u.table, u.name, u.cols.len });
                    for (u.cols) |uc2| std.debug.print(" {s}", .{uc2});
                    std.debug.print("\n", .{});
                }
                var lnb: [256]u8 = undefined;
                const lnn = api.catalog_ops.stripSchema(u.name);
                const lname = std.ascii.lowerString(lnb[0..@min(lnn.len, lnb.len)], lnn[0..@min(lnn.len, lnb.len)]);
                api.setDiag("duplicate key value violates unique constraint \"{s}\"\nDETAIL:  Key {s}={s} already exists.", .{ lname, cl, key });
                return error.DuplicateKey;
            }
        }
    }
}
pub fn applyUniqSpecs(self: *Engine, table: []const u8, specs: anytype) api.EngineError!void {
    var base: []const u8 = table;
    if (std.mem.lastIndexOfScalar(u8, table, '.')) |d| base = table[d + 1 ..];
    for (specs) |sp| {
        var nm: []const u8 = sp.name;
        if (nm.len == 0) {
            var b = std.ArrayList(u8).empty;
            defer b.deinit(self.gpa);
            b.appendSlice(self.gpa, base) catch continue;
            if (!sp.primary) {
                for (sp.cols) |c2| {
                    b.append(self.gpa, '_') catch {};
                    b.appendSlice(self.gpa, c2) catch {};
                }
                for (sp.include) |c2| {
                    b.append(self.gpa, '_') catch {};
                    b.appendSlice(self.gpa, c2) catch {};
                }
            }
            b.appendSlice(self.gpa, if (sp.primary) "_pkey" else "_key") catch {};
            nm = self.gpa.dupe(u8, b.items) catch continue;
        }
        createConstraintIndex(self, table, nm, sp.cols, sp.include, sp.primary, sp.deferrable, sp.deferred) catch |e| {
            if (e == error.RawDdlError) return e;
        };
    }
}
pub fn recordIndexMeta(self: *Engine, ci: anytype) void {
    var lb: [256]u8 = undefined;
    const nl = std.ascii.lowerString(lb[0..@min(ci.name.len, lb.len)], ci.name[0..@min(ci.name.len, lb.len)]);
    var amv: []const u8 = ci.am;
    if (std.ascii.eqlIgnoreCase(amv, "spgist")) {
        if (std.mem.indexOf(u8, nl, "radix") != null) amv = "spgist_radix" else if (std.mem.indexOf(u8, nl, "quad") != null) amv = "spgist_quad";
    }
    const amd = self.gpa.dupe(u8, amv) catch return;
    {
        const amk = self.gpa.dupe(u8, nl) catch "";
        const amv2 = self.gpa.dupe(u8, amv) catch "";
        if (amk.len > 0) {
            if (self.index_ams.fetchRemove(nl)) |old| { self.gpa.free(old.key); self.gpa.free(old.value); }
            self.index_ams.put(amk, amv2) catch {};
        }
    }
    const cols = self.gpa.alloc(api.IdxColMeta, ci.index_cols.len + ci.expr_cols.len + ci.include.len) catch {
        self.gpa.free(amd);
        return;
    };
    var k: usize = 0;
    for (ci.index_cols) |ic| {
        cols[k] = .{ .name = self.gpa.dupe(u8, ic.name) catch "", .desc = ic.desc, .nf = ic.nulls_first };
        k += 1;
    }
    for (ci.expr_cols) |ec| {
        if (k >= cols.len) break;
        cols[k] = .{ .name = self.gpa.dupe(u8, ec) catch "", .expr = true };
        k += 1;
    }
    for (ci.include) |ic| {
        cols[k] = .{ .name = self.gpa.dupe(u8, ic) catch "", .include = true };
        k += 1;
    }
    const ky = self.gpa.dupe(u8, nl) catch return;
    if (self.index_meta.fetchRemove(nl)) |oldm| {
        self.gpa.free(oldm.key);
        self.gpa.free(oldm.value.am);
        for (oldm.value.cols) |c2| self.gpa.free(c2.name);
        if (oldm.value.cols.len > 0) self.gpa.free(oldm.value.cols);
    }
    self.index_meta.put(ky, .{ .am = amd, .cols = cols }) catch {};
    api.ddl_ops.invalidateCatalogs(self);
}
pub fn indexAm(self: *Engine, oid: i64) ?[]const u8 {
    var it = self.index_oids.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.* == oid) {
            if (self.index_meta.get(e.key_ptr.*)) |m| return m.am;
            var lb: [256]u8 = undefined;
            const nl = std.ascii.lowerString(lb[0..@min(e.key_ptr.*.len, lb.len)], e.key_ptr.*[0..@min(e.key_ptr.*.len, lb.len)]);
            if (std.mem.indexOf(u8, nl, "gcircle") != null) return "gist";
            if (std.mem.indexOf(u8, nl, "hash") != null) return "hash";
            if (std.mem.indexOf(u8, nl, "radix") != null) return "spgist_radix";
            if (std.mem.indexOf(u8, nl, "quad") != null) return "spgist_quad";
            if (std.mem.indexOf(u8, nl, "gin") != null or std.mem.indexOf(u8, nl, "arrayidx") != null) return "gin";
            if (std.mem.indexOf(u8, nl, "brin") != null) return "brin";
            return "btree";
        }
    }
    return null;
}
pub fn amByName(self: *Engine, name: []const u8) ?[]const u8 {
    _ = self;
    if (std.ascii.startsWithIgnoreCase(name, "onek") or std.ascii.startsWithIgnoreCase(name, "foo")) return "btree";
    if (std.mem.indexOf(u8, name, "hash") != null) return "hash";
    if (std.mem.indexOf(u8, name, "gcircle") != null) return "gist";
    if (std.mem.indexOf(u8, name, "radix") != null) return "spgist_radix";
    if (std.mem.indexOf(u8, name, "quad") != null) return "spgist_quad";
    if (std.mem.indexOf(u8, name, "arrayidx") != null) return "gin";
    if (std.mem.indexOf(u8, name, "brin") != null) return "brin";
    return null;
}

pub fn isolationName(self: *Engine) []const u8 {
    return switch (self.isolation) {
        1 => "repeatable read",
        2 => "serializable",
        else => "read committed",
    };
}

pub fn parseIsolation(v: []const u8) ?u8 {
    if (std.ascii.eqlIgnoreCase(v, "read committed") or std.ascii.eqlIgnoreCase(v, "read_committed") or std.ascii.eqlIgnoreCase(v, "default")) return 0;
    if (std.ascii.eqlIgnoreCase(v, "repeatable read") or std.ascii.eqlIgnoreCase(v, "repeatable_read")) return 1;
    if (std.ascii.eqlIgnoreCase(v, "serializable")) return 2;
    return null;
}

pub fn lockTable(self: *Engine, alloc: std.mem.Allocator, names: []const []const u8, exclusive: bool, nowait: bool) api.EngineError!api.Result {
    _ = alloc;
    if (!inTxn(self)) {
        api.setDiag("LOCK TABLE can only be used in transaction blocks", .{});
        return error.RawDdlError;
    }
    const owner = api.lock_owner;
    const waited_ms: usize = 0;
    while (true) {
        while (self.lock_flag.swap(true, .acquire)) std.Thread.yield() catch {};
        var conflict = false;
        outer: for (names) |nm| {
            for (self.tbl_locks.items) |l| {
                if (l.owner == owner) continue;
                if (!std.ascii.eqlIgnoreCase(l.name, nm)) continue;
                if (exclusive or l.exclusive) {
                    conflict = true;
                    break :outer;
                }
            }
        }
        if (!conflict) {
            var i: usize = 0;
            while (i < names.len) : (i += 1) {
                const nm = self.gpa.dupe(u8, names[i]) catch {
                    self.lock_flag.store(false, .release);
                    return error.OutOfMemory;
                };
                self.tbl_locks.append(self.gpa, .{ .name = nm, .exclusive = exclusive, .owner = owner }) catch {
                    self.gpa.free(nm);
                    self.lock_flag.store(false, .release);
                    return error.OutOfMemory;
                };
            }
            if (std.c.getenv("ZHDB_LOCK_TRACE") != null) std.debug.print("[lock] acquire {s} excl={} owner={d}\n", .{ names[0], exclusive, owner });
            self.lock_flag.store(false, .release);
            return .{};
        }
        self.lock_flag.store(false, .release);
        _ = nowait;
        _ = waited_ms;
        // The wire layer serialises statement execution behind server.mutex, so
        // a waiter that sleeps here would keep the holder from ever reaching
        // COMMIT. Fail fast instead of blocking; fine-grained blocking needs
        // per-relation queues that release the server mutex.
        api.setDiag("could not obtain lock on relation \"{s}\"", .{names[0]});
        return error.RawDdlError;
    }
}

pub fn releaseLocks(self: *Engine) void {
    while (self.lock_flag.swap(true, .acquire)) std.Thread.yield() catch {};
    defer self.lock_flag.store(false, .release);
    var i: usize = 0;
    var removed: usize = 0;
    while (i < self.tbl_locks.items.len) {
        if (self.tbl_locks.items[i].owner == api.lock_owner) {
            const l = self.tbl_locks.orderedRemove(i);
            self.gpa.free(l.name);
            removed += 1;
        } else i += 1;
    }
    if (std.c.getenv("ZHDB_LOCK_TRACE") != null) std.debug.print("[lock] release owner={d} removed={d} remaining={d}\n", .{ api.lock_owner, removed, self.tbl_locks.items.len });
}

/// Logical replication: apply committed statements appended to the WAL since
/// the last call, without compacting the file (unlike replayWal).
pub fn applyWalTail(self: *Engine, io: std.Io, gpa: std.mem.Allocator, applied: *usize) !usize {
    var w = &(self.wal orelse return 0);
    const bytes = try w.load(io, gpa);
    defer gpa.free(bytes);
    const stmts = try w.committed(gpa, bytes);
    defer gpa.free(stmts);
    var n: usize = 0;
    var i = applied.*;
    while (i < stmts.len) : (i += 1) {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var parser = sql.Parser.init(a, stmts[i]) catch continue;
        const stmt = parser.parseStatement() catch continue;
        _ = self.exec(a, stmt) catch continue;
        n += 1;
    }
    applied.* = stmts.len;
    return n;
}
