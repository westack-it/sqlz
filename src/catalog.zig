const std = @import("std");
const parser = @import("sqlz_parser");
const pg = parser.ast;

/// Canonical DDL snapshots of a catalog.
pub const snapshot = @import("catalog_snapshot.zig");

pub const Origin = struct {
    path: []const u8,
    revision: ?[]const u8,
    offset: usize,
    line: usize,
    column: usize,

    fn deinit(self: *Origin, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        if (self.revision) |revision| allocator.free(revision);
        self.* = undefined;
    }
};

pub const Source = struct {
    path: []const u8,
    sql: []const u8,
    revision: ?[]const u8 = null,
    /// How `sql` is lexed when expression text is taken from it.
    dialect: parser.lexer.Dialect = .postgres,
};

pub const Column = struct {
    name: []const u8,
    database_type: []const u8,
    /// Canonical type modifiers such as `(255)` or `(10,2)`.
    type_modifiers: ?[]const u8 = null,
    array_dimensions: u8 = 0,
    /// Canonical `DEFAULT` expression text, when replay had its source.
    default: ?[]const u8 = null,
    identity: Identity = .none,
    /// Canonical `GENERATED ALWAYS AS (...)` expression text.
    generated: ?[]const u8 = null,
    generated_stored: bool = false,
    nullable: bool,
    primary_key: bool,
    unique: bool,
    origin: ?Origin = null,
};

pub const Identity = enum { none, always, by_default };

pub const ReferentialAction = enum {
    no_action,
    restrict,
    cascade,
    set_null,
    set_default,

    pub fn sql(self: ReferentialAction) []const u8 {
        return switch (self) {
            .no_action => "NO ACTION",
            .restrict => "RESTRICT",
            .cascade => "CASCADE",
            .set_null => "SET NULL",
            .set_default => "SET DEFAULT",
        };
    }

    fn fromCode(code: ?[]const u8) ReferentialAction {
        const value = code orelse return .no_action;
        if (value.len == 0) return .no_action;
        return switch (value[0]) {
            'r' => .restrict,
            'c' => .cascade,
            'n' => .set_null,
            'd' => .set_default,
            else => .no_action,
        };
    }
};

pub const ForeignKey = struct {
    /// The explicit constraint name; null when the database chooses one.
    name: ?[]const u8 = null,
    columns: [][]const u8,
    referenced_table: []const u8,
    /// Empty when the reference names the referenced table's primary key.
    referenced_columns: [][]const u8,
    on_delete: ReferentialAction = .no_action,
    on_update: ReferentialAction = .no_action,

    fn deinit(self: *ForeignKey, allocator: std.mem.Allocator) void {
        freeOptional(allocator, self.name);
        freeStrings(allocator, self.columns);
        allocator.free(self.referenced_table);
        freeStrings(allocator, self.referenced_columns);
        self.* = undefined;
    }

    fn clone(self: *const ForeignKey, allocator: std.mem.Allocator) std.mem.Allocator.Error!ForeignKey {
        const name = try dupeOptional(allocator, self.name);
        errdefer freeOptional(allocator, name);
        const columns = try dupeStrings(allocator, self.columns);
        errdefer freeStrings(allocator, columns);
        const referenced_table = try allocator.dupe(u8, self.referenced_table);
        errdefer allocator.free(referenced_table);
        return .{
            .name = name,
            .columns = columns,
            .referenced_table = referenced_table,
            .referenced_columns = try dupeStrings(allocator, self.referenced_columns),
            .on_delete = self.on_delete,
            .on_update = self.on_update,
        };
    }

    fn eql(self: *const ForeignKey, other: *const ForeignKey) bool {
        return optionalEql(self.name, other.name) and stringsEql(self.columns, other.columns) and
            std.mem.eql(u8, self.referenced_table, other.referenced_table) and
            stringsEql(self.referenced_columns, other.referenced_columns) and
            self.on_delete == other.on_delete and self.on_update == other.on_update;
    }
};

pub const Check = struct {
    name: ?[]const u8 = null,
    /// Canonical expression text inside `CHECK (...)`.
    expression: []const u8,

    fn deinit(self: *Check, allocator: std.mem.Allocator) void {
        freeOptional(allocator, self.name);
        allocator.free(self.expression);
        self.* = undefined;
    }

    fn clone(self: *const Check, allocator: std.mem.Allocator) std.mem.Allocator.Error!Check {
        const name = try dupeOptional(allocator, self.name);
        errdefer freeOptional(allocator, name);
        return .{ .name = name, .expression = try allocator.dupe(u8, self.expression) };
    }

    fn eql(self: *const Check, other: *const Check) bool {
        return optionalEql(self.name, other.name) and std.mem.eql(u8, self.expression, other.expression);
    }
};

/// A UNIQUE constraint over two or more columns. A single-column one is the
/// column's `unique` flag.
pub const UniqueConstraint = struct {
    name: ?[]const u8 = null,
    columns: [][]const u8,

    fn deinit(self: *UniqueConstraint, allocator: std.mem.Allocator) void {
        freeOptional(allocator, self.name);
        freeStrings(allocator, self.columns);
        self.* = undefined;
    }

    fn clone(self: *const UniqueConstraint, allocator: std.mem.Allocator) std.mem.Allocator.Error!UniqueConstraint {
        const name = try dupeOptional(allocator, self.name);
        errdefer freeOptional(allocator, name);
        return .{ .name = name, .columns = try dupeStrings(allocator, self.columns) };
    }

    fn eql(self: *const UniqueConstraint, other: *const UniqueConstraint) bool {
        return optionalEql(self.name, other.name) and stringsEql(self.columns, other.columns);
    }
};

pub const Index = struct {
    allocator: std.mem.Allocator,
    name: []const u8,
    table_name: []const u8,
    columns: [][]const u8,
    unique: bool,
    /// The access method when it is not the default `btree`.
    method: ?[]const u8 = null,
    /// Canonical `WHERE` predicate text of a partial index.
    predicate: ?[]const u8 = null,
    origin: ?Origin = null,

    pub fn deinit(self: *Index) void {
        freeOptional(self.allocator, self.method);
        freeOptional(self.allocator, self.predicate);
        self.allocator.free(self.name);
        self.allocator.free(self.table_name);
        for (self.columns) |column| self.allocator.free(column);
        self.allocator.free(self.columns);
        if (self.origin) |*origin| origin.deinit(self.allocator);
        self.* = undefined;
    }
};

pub const Table = struct {
    allocator: std.mem.Allocator,
    name: []const u8,
    is_view: bool = false,
    /// A view's `CREATE VIEW` statement as written, when replay had its source.
    definition: ?[]const u8 = null,
    columns: std.StringArrayHashMapUnmanaged(Column) = .empty,
    foreign_keys: std.ArrayList(ForeignKey) = .empty,
    checks: std.ArrayList(Check) = .empty,
    unique_constraints: std.ArrayList(UniqueConstraint) = .empty,
    origin: ?Origin = null,

    pub fn deinit(self: *Table) void {
        for (self.columns.values()) |*column| freeColumn(self.allocator, column);
        self.columns.deinit(self.allocator);
        for (self.foreign_keys.items) |*value| value.deinit(self.allocator);
        self.foreign_keys.deinit(self.allocator);
        for (self.checks.items) |*value| value.deinit(self.allocator);
        self.checks.deinit(self.allocator);
        for (self.unique_constraints.items) |*value| value.deinit(self.allocator);
        self.unique_constraints.deinit(self.allocator);
        if (self.origin) |*origin| origin.deinit(self.allocator);
        if (self.definition) |definition| self.allocator.free(definition);
        self.allocator.free(self.name);
        self.* = undefined;
    }
};

pub const TypeKind = enum { enumeration, domain };

pub const DatabaseType = struct {
    allocator: std.mem.Allocator,
    name: []const u8,
    kind: TypeKind,
    base_type: ?[]const u8 = null,
    enum_values: [][]const u8 = &.{},
    origin: ?Origin = null,

    pub fn deinit(self: *DatabaseType) void {
        self.allocator.free(self.name);
        if (self.base_type) |base| self.allocator.free(base);
        for (self.enum_values) |value| self.allocator.free(value);
        self.allocator.free(self.enum_values);
        if (self.origin) |*origin| origin.deinit(self.allocator);
        self.* = undefined;
    }
};

pub const Error = error{
    InvalidAst,
    UnsupportedStatement,
    DuplicateTable,
    DuplicateColumn,
    MissingTable,
    MissingColumn,
    DuplicateIndex,
    MissingIndex,
    DuplicateType,
    MissingType,
    DuplicateEnumValue,
    UnsupportedArrayDimensions,
    MissingConstraint,
} || std.mem.Allocator.Error;

pub const Catalog = struct {
    allocator: std.mem.Allocator,
    tables: std.StringArrayHashMapUnmanaged(Table) = .empty,
    indexes: std.StringArrayHashMapUnmanaged(Index) = .empty,
    types: std.StringArrayHashMapUnmanaged(DatabaseType) = .empty,
    /// Schemas created by `CREATE SCHEMA`, in creation order.
    schemas: std.StringArrayHashMapUnmanaged(void) = .empty,
    postgres_search_path: []const []const u8 = &.{},
    active_source: ?Source = null,
    /// Byte range of the statement being applied within `active_source`.
    active_statement: ?struct { start: usize, end: usize } = null,

    pub fn init(allocator: std.mem.Allocator) Catalog {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Catalog) void {
        var iterator = self.tables.iterator();
        while (iterator.next()) |entry| entry.value_ptr.deinit();
        self.tables.deinit(self.allocator);
        var indexes = self.indexes.iterator();
        while (indexes.next()) |entry| entry.value_ptr.deinit();
        self.indexes.deinit(self.allocator);
        var types = self.types.iterator();
        while (types.next()) |entry| entry.value_ptr.deinit();
        self.types.deinit(self.allocator);
        for (self.schemas.keys()) |schema| self.allocator.free(schema);
        self.schemas.deinit(self.allocator);
        for (self.postgres_search_path) |schema| self.allocator.free(schema);
        self.allocator.free(self.postgres_search_path);
        self.* = undefined;
    }

    pub fn table(self: *const Catalog, name: []const u8) ?*const Table {
        if (self.tables.getPtr(name)) |value| return value;
        if (std.mem.indexOfScalar(u8, name, '.') != null) return null;
        for (self.postgres_search_path) |schema| {
            const qualified = std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ schema, name }) catch return null;
            defer self.allocator.free(qualified);
            if (self.tables.getPtr(qualified)) |value| return value;
        }
        return null;
    }

    pub fn setPostgresSearchPath(
        self: *Catalog,
        search_path: []const []const u8,
    ) std.mem.Allocator.Error!void {
        const owned = try self.allocator.alloc([]const u8, search_path.len);
        var initialized: usize = 0;
        errdefer {
            for (owned[0..initialized]) |schema| self.allocator.free(schema);
            self.allocator.free(owned);
        }
        for (search_path, owned) |schema, *destination| {
            destination.* = try self.allocator.dupe(u8, schema);
            initialized += 1;
        }
        for (self.postgres_search_path) |schema| self.allocator.free(schema);
        self.allocator.free(self.postgres_search_path);
        self.postgres_search_path = owned;
    }

    pub fn databaseType(self: *const Catalog, name: []const u8) ?*const DatabaseType {
        if (self.types.getPtr(name)) |value| return value;
        if (std.mem.indexOfScalar(u8, name, '.') != null) return null;
        for (self.postgres_search_path) |schema| {
            const qualified = std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ schema, name }) catch return null;
            defer self.allocator.free(qualified);
            if (self.types.getPtr(qualified)) |value| return value;
        }
        return null;
    }

    pub fn baseDatabaseType(self: *const Catalog, name: []const u8) []const u8 {
        var current = name;
        var depth: usize = 0;
        while (depth < 64) : (depth += 1) {
            const custom = self.databaseType(current) orelse return current;
            if (custom.kind != .domain) return custom.name;
            current = custom.base_type orelse return custom.name;
        }
        return current;
    }

    pub fn clone(self: *const Catalog, allocator: std.mem.Allocator) std.mem.Allocator.Error!Catalog {
        var copy = Catalog.init(allocator);
        errdefer copy.deinit();
        try copy.setPostgresSearchPath(self.postgres_search_path);

        var tables = self.tables.iterator();
        while (tables.next()) |entry| {
            const source = entry.value_ptr;
            var table_copy: Table = .{
                .allocator = allocator,
                .name = try allocator.dupe(u8, source.name),
                .is_view = source.is_view,
                .origin = try cloneOrigin(allocator, source.origin),
            };
            errdefer table_copy.deinit();
            if (source.definition) |definition| table_copy.definition = try allocator.dupe(u8, definition);
            var columns = source.columns.iterator();
            while (columns.next()) |column_entry| {
                const column = column_entry.value_ptr;
                const name = try allocator.dupe(u8, column.name);
                errdefer allocator.free(name);
                const database_type = try allocator.dupe(u8, column.database_type);
                errdefer allocator.free(database_type);
                const type_modifiers = try dupeOptional(allocator, column.type_modifiers);
                errdefer freeOptional(allocator, type_modifiers);
                const default = try dupeOptional(allocator, column.default);
                errdefer freeOptional(allocator, default);
                const generated = try dupeOptional(allocator, column.generated);
                errdefer freeOptional(allocator, generated);
                try table_copy.columns.putNoClobber(allocator, name, .{
                    .name = name,
                    .database_type = database_type,
                    .type_modifiers = type_modifiers,
                    .default = default,
                    .identity = column.identity,
                    .generated = generated,
                    .generated_stored = column.generated_stored,
                    .array_dimensions = column.array_dimensions,
                    .nullable = column.nullable,
                    .primary_key = column.primary_key,
                    .unique = column.unique,
                    .origin = try cloneOrigin(allocator, column.origin),
                });
            }
            try table_copy.foreign_keys.ensureTotalCapacity(allocator, source.foreign_keys.items.len);
            for (source.foreign_keys.items) |*value| table_copy.foreign_keys.appendAssumeCapacity(try value.clone(allocator));
            try table_copy.checks.ensureTotalCapacity(allocator, source.checks.items.len);
            for (source.checks.items) |*value| table_copy.checks.appendAssumeCapacity(try value.clone(allocator));
            try table_copy.unique_constraints.ensureTotalCapacity(allocator, source.unique_constraints.items.len);
            for (source.unique_constraints.items) |*value| table_copy.unique_constraints.appendAssumeCapacity(try value.clone(allocator));
            try copy.tables.putNoClobber(allocator, table_copy.name, table_copy);
        }
        try copy.schemas.ensureTotalCapacity(allocator, self.schemas.count());
        for (self.schemas.keys()) |schema| copy.schemas.putAssumeCapacity(try allocator.dupe(u8, schema), {});

        var indexes = self.indexes.iterator();
        while (indexes.next()) |entry| {
            const source = entry.value_ptr;
            const name = try allocator.dupe(u8, source.name);
            errdefer allocator.free(name);
            const table_name = try allocator.dupe(u8, source.table_name);
            errdefer allocator.free(table_name);
            const columns = try allocator.alloc([]const u8, source.columns.len);
            var copied: usize = 0;
            errdefer {
                for (columns[0..copied]) |column| allocator.free(column);
                allocator.free(columns);
            }
            for (source.columns, 0..) |column, index| {
                columns[index] = try allocator.dupe(u8, column);
                copied += 1;
            }
            const method = try dupeOptional(allocator, source.method);
            errdefer freeOptional(allocator, method);
            const predicate = try dupeOptional(allocator, source.predicate);
            errdefer freeOptional(allocator, predicate);
            try copy.indexes.putNoClobber(allocator, name, .{
                .allocator = allocator,
                .name = name,
                .table_name = table_name,
                .columns = columns,
                .unique = source.unique,
                .method = method,
                .predicate = predicate,
                .origin = try cloneOrigin(allocator, source.origin),
            });
        }
        var types = self.types.iterator();
        while (types.next()) |entry| {
            const source = entry.value_ptr;
            const name = try allocator.dupe(u8, source.name);
            errdefer allocator.free(name);
            const base_type = if (source.base_type) |base| try allocator.dupe(u8, base) else null;
            errdefer if (base_type) |base| allocator.free(base);
            const values = try allocator.alloc([]const u8, source.enum_values.len);
            var copied: usize = 0;
            errdefer {
                for (values[0..copied]) |value| allocator.free(value);
                allocator.free(values);
            }
            for (source.enum_values, values) |value, *destination| {
                destination.* = try allocator.dupe(u8, value);
                copied += 1;
            }
            try copy.types.putNoClobber(allocator, name, .{
                .allocator = allocator,
                .name = name,
                .kind = source.kind,
                .base_type = base_type,
                .enum_values = values,
                .origin = try cloneOrigin(allocator, source.origin),
            });
        }
        return copy;
    }

    pub fn eql(self: *const Catalog, other: *const Catalog) bool {
        if (self.tables.count() != other.tables.count() or
            self.indexes.count() != other.indexes.count() or
            self.types.count() != other.types.count() or
            self.schemas.count() != other.schemas.count()) return false;
        for (self.schemas.keys()) |schema| if (!other.schemas.contains(schema)) return false;

        var tables = self.tables.iterator();
        while (tables.next()) |entry| {
            const right = other.tables.get(entry.key_ptr.*) orelse return false;
            const left = entry.value_ptr;
            if (left.is_view != right.is_view or left.columns.count() != right.columns.count())
                return false;
            var columns = left.columns.iterator();
            while (columns.next()) |column_entry| {
                const right_column = right.columns.get(column_entry.key_ptr.*) orelse return false;
                const left_column = column_entry.value_ptr;
                if (!std.mem.eql(u8, left_column.database_type, right_column.database_type) or
                    !optionalEql(left_column.type_modifiers, right_column.type_modifiers) or
                    !optionalEql(left_column.default, right_column.default) or
                    left_column.identity != right_column.identity or
                    !optionalEql(left_column.generated, right_column.generated) or
                    left_column.generated_stored != right_column.generated_stored or
                    left_column.array_dimensions != right_column.array_dimensions or
                    left_column.nullable != right_column.nullable or
                    left_column.primary_key != right_column.primary_key or
                    left_column.unique != right_column.unique) return false;
            }
            if (!listEql(ForeignKey, left.foreign_keys.items, right.foreign_keys.items) or
                !listEql(Check, left.checks.items, right.checks.items) or
                !listEql(UniqueConstraint, left.unique_constraints.items, right.unique_constraints.items))
                return false;
        }

        var indexes = self.indexes.iterator();
        while (indexes.next()) |entry| {
            const right = other.indexes.get(entry.key_ptr.*) orelse return false;
            const left = entry.value_ptr;
            if (!std.mem.eql(u8, left.table_name, right.table_name) or
                left.unique != right.unique or left.columns.len != right.columns.len or
                !optionalEql(left.method, right.method) or !optionalEql(left.predicate, right.predicate))
                return false;
            for (left.columns, right.columns) |left_column, right_column| {
                if (!std.mem.eql(u8, left_column, right_column)) return false;
            }
        }
        var types = self.types.iterator();
        while (types.next()) |entry| {
            const right = other.types.get(entry.key_ptr.*) orelse return false;
            const left = entry.value_ptr;
            if (left.kind != right.kind or left.enum_values.len != right.enum_values.len or
                (left.base_type == null) != (right.base_type == null)) return false;
            if (left.base_type) |base| if (!std.mem.eql(u8, base, right.base_type.?)) return false;
            for (left.enum_values, right.enum_values) |left_value, right_value|
                if (!std.mem.eql(u8, left_value, right_value)) return false;
        }
        return true;
    }

    pub fn applyParserTree(self: *Catalog, tree: *const pg.PgQuery__ParseResult) Error!void {
        return self.applyParserTreeWithSource(tree, null);
    }

    pub fn applyParserTreeWithSource(
        self: *Catalog,
        tree: *const pg.PgQuery__ParseResult,
        source: ?Source,
    ) Error!void {
        const previous = self.active_source;
        self.active_source = source;
        defer self.active_source = previous;
        const previous_statement = self.active_statement;
        defer self.active_statement = previous_statement;
        for (rawSlice(tree.stmts, tree.n_stmts)) |raw| {
            if (raw == null or raw.*.stmt == null) return error.InvalidAst;
            self.active_statement = self.statementRange(raw);
            const node = raw.*.stmt;
            switch (node.*.node_case) {
                pg.PG_QUERY__NODE__NODE_CREATE_STMT => try self.applyCreateTable(node.*.unnamed_0.create_stmt),
                pg.PG_QUERY__NODE__NODE_VIEW_STMT => try self.applyCreateView(node.*.unnamed_0.view_stmt, raw),
                pg.PG_QUERY__NODE__NODE_INDEX_STMT => try self.applyCreateIndex(node.*.unnamed_0.index_stmt),
                pg.PG_QUERY__NODE__NODE_ALTER_TABLE_STMT => try self.applyAlterTable(node.*.unnamed_0.alter_table_stmt),
                pg.PG_QUERY__NODE__NODE_RENAME_STMT => try self.applyRename(node.*.unnamed_0.rename_stmt),
                pg.PG_QUERY__NODE__NODE_DROP_STMT => try self.applyDrop(node.*.unnamed_0.drop_stmt),
                pg.PG_QUERY__NODE__NODE_CREATE_ENUM_STMT => try self.applyCreateEnum(node.*.unnamed_0.create_enum_stmt),
                pg.PG_QUERY__NODE__NODE_ALTER_ENUM_STMT => try self.applyAlterEnum(node.*.unnamed_0.alter_enum_stmt),
                pg.PG_QUERY__NODE__NODE_CREATE_DOMAIN_STMT => try self.applyCreateDomain(node.*.unnamed_0.create_domain_stmt),
                pg.PG_QUERY__NODE__NODE_CREATE_SCHEMA_STMT => try self.applyCreateSchema(node.*.unnamed_0.create_schema_stmt),
                else => return error.UnsupportedStatement,
            }
        }
    }

    fn applyCreateTable(self: *Catalog, create_ptr: [*c]pg.PgQuery__CreateStmt) Error!void {
        if (create_ptr == null or create_ptr.*.relation == null) return error.InvalidAst;
        const create = create_ptr.*;
        const table_name = try relationName(self.allocator, create.relation);
        defer self.allocator.free(table_name);
        if (self.tables.contains(table_name)) return error.DuplicateTable;

        var table_value: Table = .{
            .allocator = self.allocator,
            .name = try self.allocator.dupe(u8, table_name),
            .origin = try self.originAt(create.relation.*.location),
        };
        errdefer table_value.deinit();

        for (nodeSlice(create.table_elts, create.n_table_elts)) |element| {
            if (element.*.node_case == pg.PG_QUERY__NODE__NODE_COLUMN_DEF)
                try self.addColumn(
                    &table_value,
                    element.*.unnamed_0.column_def,
                    try self.originAt(element.*.unnamed_0.column_def.*.location),
                );
        }
        for (nodeSlice(create.table_elts, create.n_table_elts)) |element| {
            if (element.*.node_case == pg.PG_QUERY__NODE__NODE_CONSTRAINT)
                try self.applyTableConstraint(&table_value, element.*.unnamed_0.constraint, null);
        }
        if (table_value.columns.count() == 0) return error.InvalidAst;
        try self.tables.putNoClobber(self.allocator, table_value.name, table_value);
    }

    /// Applies a table constraint. `column` names the column a column-level
    /// constraint belongs to.
    fn applyTableConstraint(
        self: *const Catalog,
        target_table: *Table,
        constraint_ptr: [*c]pg.PgQuery__Constraint,
        column: ?[]const u8,
    ) Error!void {
        if (constraint_ptr == null) return error.InvalidAst;
        const constraint = constraint_ptr.*;
        const allocator = target_table.allocator;
        switch (constraint.contype) {
            pg.PG_QUERY__CONSTR_TYPE__CONSTR_PRIMARY, pg.PG_QUERY__CONSTR_TYPE__CONSTR_UNIQUE => {
                const primary = constraint.contype == pg.PG_QUERY__CONSTR_TYPE__CONSTR_PRIMARY;
                const keys = nodeSlice(constraint.keys, constraint.n_keys);
                if (keys.len == 0) {
                    const name = column orelse return error.InvalidAst;
                    const target = target_table.columns.getPtr(name) orelse return error.MissingColumn;
                    target.unique = true;
                    if (primary) {
                        target.primary_key = true;
                        target.nullable = false;
                    }
                    return;
                }
                if (!primary and keys.len > 1) {
                    const columns = try keyColumns(allocator, target_table, keys);
                    errdefer freeStrings(allocator, columns);
                    const name = try dupeOptional(allocator, constraintName(constraint));
                    errdefer freeOptional(allocator, name);
                    try target_table.unique_constraints.append(allocator, .{ .name = name, .columns = columns });
                    return;
                }
                for (keys) |item| {
                    const name = nodeString(item) orelse return error.InvalidAst;
                    const target = target_table.columns.getPtr(name) orelse return error.MissingColumn;
                    target.unique = true;
                    if (primary) {
                        target.primary_key = true;
                        target.nullable = false;
                    }
                }
            },
            pg.PG_QUERY__CONSTR_TYPE__CONSTR_CHECK => {
                // Without migration source there is no expression text to keep.
                const expression = try self.expressionText(constraint.location, .check) orelse return;
                errdefer allocator.free(expression);
                const name = try dupeOptional(allocator, constraintName(constraint));
                errdefer freeOptional(allocator, name);
                try target_table.checks.append(allocator, .{ .name = name, .expression = expression });
            },
            pg.PG_QUERY__CONSTR_TYPE__CONSTR_FOREIGN => {
                const own = nodeSlice(constraint.fk_attrs, constraint.n_fk_attrs);
                const columns = if (own.len != 0)
                    try keyColumns(allocator, target_table, own)
                else blk: {
                    const name = column orelse return error.InvalidAst;
                    break :blk try dupeStrings(allocator, &.{name});
                };
                errdefer freeStrings(allocator, columns);
                const referenced_table = try relationName(allocator, constraint.pktable);
                errdefer allocator.free(referenced_table);
                const referenced_columns = try nodeStrings(allocator, nodeSlice(constraint.pk_attrs, constraint.n_pk_attrs));
                errdefer freeStrings(allocator, referenced_columns);
                if (referenced_columns.len != 0 and referenced_columns.len != columns.len) return error.InvalidAst;
                const name = try dupeOptional(allocator, constraintName(constraint));
                errdefer freeOptional(allocator, name);
                try target_table.foreign_keys.append(allocator, .{
                    .name = name,
                    .columns = columns,
                    .referenced_table = referenced_table,
                    .referenced_columns = referenced_columns,
                    .on_delete = .fromCode(cString(constraint.fk_del_action)),
                    .on_update = .fromCode(cString(constraint.fk_upd_action)),
                });
            },
            // NOT NULL, DEFAULT, and similar column-level properties are
            // handled by `addColumn`; other kinds carry no catalog fact.
            else => {},
        }
    }

    fn addColumn(self: *const Catalog, target_table: *Table, definition_ptr: [*c]pg.PgQuery__ColumnDef, origin: ?Origin) Error!void {
        var owned_origin = origin;
        errdefer if (owned_origin) |*value| value.deinit(target_table.allocator);
        if (definition_ptr == null or definition_ptr.*.type_name == null) return error.InvalidAst;
        const definition = definition_ptr.*;
        const column_name = cString(definition.colname) orelse return error.InvalidAst;
        if (target_table.columns.contains(column_name)) return error.DuplicateColumn;
        const parsed_type = try parsedTypeName(target_table.allocator, definition.type_name);
        defer target_table.allocator.free(parsed_type.name);

        var nullable = true;
        var identity: Identity = .none;
        var generated_stored = false;
        var default: ?[]const u8 = null;
        errdefer freeOptional(target_table.allocator, default);
        var generated: ?[]const u8 = null;
        errdefer freeOptional(target_table.allocator, generated);
        for (nodeSlice(definition.constraints, definition.n_constraints)) |item| {
            if (item.*.node_case != pg.PG_QUERY__NODE__NODE_CONSTRAINT) continue;
            const constraint = item.*.unnamed_0.constraint;
            switch (constraint.*.contype) {
                pg.PG_QUERY__CONSTR_TYPE__CONSTR_NOTNULL => nullable = false,
                pg.PG_QUERY__CONSTR_TYPE__CONSTR_DEFAULT => {
                    freeOptional(target_table.allocator, default);
                    default = null;
                    default = try self.expressionText(constraint.*.location, .default_value);
                },
                pg.PG_QUERY__CONSTR_TYPE__CONSTR_IDENTITY => {
                    const when = cString(constraint.*.generated_when) orelse "a";
                    identity = if (when.len != 0 and when[0] == 'd') .by_default else .always;
                    nullable = false;
                },
                pg.PG_QUERY__CONSTR_TYPE__CONSTR_GENERATED => {
                    freeOptional(target_table.allocator, generated);
                    generated = null;
                    generated = try self.expressionText(constraint.*.location, .generated);
                    const kind = cString(constraint.*.generated_kind) orelse "s";
                    generated_stored = kind.len == 0 or kind[0] != 'v';
                },
                else => {},
            }
        }

        const name = try target_table.allocator.dupe(u8, column_name);
        errdefer target_table.allocator.free(name);
        const database_type = try target_table.allocator.dupe(u8, parsed_type.name);
        errdefer target_table.allocator.free(database_type);
        const type_modifiers = try typeModifiers(target_table.allocator, definition.type_name, parsed_type.name);
        errdefer freeOptional(target_table.allocator, type_modifiers);
        try target_table.columns.putNoClobber(target_table.allocator, name, .{
            .name = name,
            .database_type = database_type,
            .type_modifiers = type_modifiers,
            .default = default,
            .identity = identity,
            .generated = generated,
            .generated_stored = generated_stored,
            .array_dimensions = parsed_type.array_dimensions,
            .nullable = nullable,
            .primary_key = false,
            .unique = false,
            .origin = owned_origin,
        });
        owned_origin = null;
        default = null;
        generated = null;
        // Key, uniqueness, check, and reference constraints apply once the column exists.
        for (nodeSlice(definition.constraints, definition.n_constraints)) |item| {
            if (item.*.node_case != pg.PG_QUERY__NODE__NODE_CONSTRAINT) continue;
            try self.applyTableConstraint(target_table, item.*.unnamed_0.constraint, column_name);
        }
    }

    const ExpressionKind = enum { default_value, check, generated };

    /// Canonical text of the expression a constraint at `location` holds: the
    /// value after `DEFAULT`, or the body of `CHECK (...)`. Null without source.
    fn expressionText(self: *const Catalog, location: c_int, kind: ExpressionKind) Error!?[]const u8 {
        const source = self.active_source orelse return null;
        const start: usize = @min(@as(usize, @intCast(@max(location, 0))), source.sql.len);
        const end = if (self.active_statement) |range| @max(range.end, start) else source.sql.len;
        var tokens: parser.lexer.Lexer = .init(source.sql[0..end], source.dialect);
        tokens.index = start;
        var token = nextCode(&tokens) orelse return error.InvalidAst;
        if (isWord(source.sql, token, "constraint")) {
            _ = nextCode(&tokens) orelse return error.InvalidAst;
            token = nextCode(&tokens) orelse return error.InvalidAst;
        }
        switch (kind) {
            .default_value => if (!isWord(source.sql, token, "default")) return error.InvalidAst,
            .check => {
                if (!isWord(source.sql, token, "check")) return error.InvalidAst;
                const open = nextCode(&tokens) orelse return error.InvalidAst;
                if (!isPunctuation(source.sql, open, "(")) return error.InvalidAst;
            },
            .generated => {
                if (!isWord(source.sql, token, "generated")) return error.InvalidAst;
                for ([_][]const u8{ "always", "as" }) |word| {
                    const next = nextCode(&tokens) orelse return error.InvalidAst;
                    if (!isWord(source.sql, next, word)) return error.InvalidAst;
                }
                const open = nextCode(&tokens) orelse return error.InvalidAst;
                if (!isPunctuation(source.sql, open, "(")) return error.InvalidAst;
            },
        }
        return try collectExpression(self.allocator, source.sql, &tokens, kind != .default_value);
    }

    /// The predicate after the top-level `WHERE` of the active CREATE INDEX.
    fn indexPredicateText(self: *const Catalog) Error!?[]const u8 {
        const source = self.active_source orelse return null;
        const range = self.active_statement orelse return null;
        var tokens: parser.lexer.Lexer = .init(source.sql[0..range.end], source.dialect);
        tokens.index = range.start;
        var depth: u32 = 0;
        while (nextCode(&tokens)) |token| {
            if (isPunctuation(source.sql, token, "(")) depth += 1;
            if (isPunctuation(source.sql, token, ")") and depth > 0) depth -= 1;
            if (depth == 0 and isWord(source.sql, token, "where"))
                return try collectExpression(self.allocator, source.sql, &tokens, true);
        }
        return error.InvalidAst;
    }

    /// The expression after `<column> SET DEFAULT` in the active ALTER TABLE.
    fn alterDefaultText(self: *const Catalog, column: []const u8) Error!?[]const u8 {
        const source = self.active_source orelse return null;
        const range = self.active_statement orelse return null;
        var tokens: parser.lexer.Lexer = .init(source.sql[0..range.end], source.dialect);
        tokens.index = range.start;
        var previous: [2]?parser.lexer.Token = .{ null, null };
        while (nextCode(&tokens)) |token| {
            if (previous[0] != null and previous[1] != null and isWord(source.sql, token, "default") and
                isWord(source.sql, previous[1].?, "set") and
                std.mem.eql(u8, identifierName(source.sql, previous[0].?), column))
                return try collectExpression(self.allocator, source.sql, &tokens, false);
            previous = .{ previous[1], token };
        }
        return error.InvalidAst;
    }

    fn applyCreateSchema(self: *Catalog, node_ptr: [*c]pg.PgQuery__CreateSchemaStmt) Error!void {
        if (node_ptr == null) return error.InvalidAst;
        const node = node_ptr.*;
        if (node.n_schema_elts != 0) return error.UnsupportedStatement;
        const name = cString(node.schemaname) orelse return error.InvalidAst;
        if (name.len == 0) return error.UnsupportedStatement;
        if (self.schemas.contains(name)) {
            if (node.if_not_exists != 0) return;
            return error.DuplicateType;
        }
        const owned = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned);
        try self.schemas.putNoClobber(self.allocator, owned, {});
    }

    fn applyCreateEnum(self: *Catalog, node_ptr: [*c]pg.PgQuery__CreateEnumStmt) Error!void {
        if (node_ptr == null) return error.InvalidAst;
        const node = node_ptr.*;
        const name = try qualifiedNodeName(self.allocator, node.type_name, node.n_type_name);
        errdefer self.allocator.free(name);
        if (self.types.contains(name)) return error.DuplicateType;
        const values = try self.allocator.alloc([]const u8, node.n_vals);
        var initialized: usize = 0;
        errdefer {
            for (values[0..initialized]) |value| self.allocator.free(value);
            self.allocator.free(values);
        }
        for (nodeSlice(node.vals, node.n_vals), values) |value_node, *value| {
            const text = nodeString(value_node) orelse return error.InvalidAst;
            for (values[0..initialized]) |existing|
                if (std.mem.eql(u8, existing, text)) return error.DuplicateEnumValue;
            value.* = try self.allocator.dupe(u8, text);
            initialized += 1;
        }
        try self.types.putNoClobber(self.allocator, name, .{
            .allocator = self.allocator,
            .name = name,
            .kind = .enumeration,
            .enum_values = values,
            .origin = try self.originAt(0),
        });
    }

    fn applyAlterEnum(self: *Catalog, node_ptr: [*c]pg.PgQuery__AlterEnumStmt) Error!void {
        if (node_ptr == null) return error.InvalidAst;
        const node = node_ptr.*;
        const old_value = cString(node.old_val);
        if (old_value != null and old_value.?.len != 0) return error.UnsupportedStatement;
        const new_value = cString(node.new_val) orelse return error.UnsupportedStatement;
        if (new_value.len == 0) return error.UnsupportedStatement;
        const name = try qualifiedNodeName(self.allocator, node.type_name, node.n_type_name);
        defer self.allocator.free(name);
        const custom = self.types.getPtr(name) orelse return error.MissingType;
        if (custom.kind != .enumeration) return error.MissingType;
        const value = new_value;
        for (custom.enum_values) |existing| {
            if (!std.mem.eql(u8, existing, value)) continue;
            if (node.skip_if_new_val_exists != 0) return;
            return error.DuplicateEnumValue;
        }
        const neighbor = cString(node.new_val_neighbor);
        const insertion = if (neighbor == null or neighbor.?.len == 0)
            custom.enum_values.len
        else
            findEnumInsertion(custom.enum_values, neighbor.?, node.new_val_is_after != 0) orelse
                return error.InvalidAst;
        const replacement = try self.allocator.alloc([]const u8, custom.enum_values.len + 1);
        errdefer self.allocator.free(replacement);
        @memcpy(replacement[0..insertion], custom.enum_values[0..insertion]);
        replacement[insertion] = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(replacement[insertion]);
        @memcpy(replacement[insertion + 1 ..], custom.enum_values[insertion..]);
        self.allocator.free(custom.enum_values);
        custom.enum_values = replacement;
    }

    fn applyCreateDomain(self: *Catalog, node_ptr: [*c]pg.PgQuery__CreateDomainStmt) Error!void {
        if (node_ptr == null or node_ptr.*.type_name == null) return error.InvalidAst;
        const node = node_ptr.*;
        const name = try qualifiedNodeName(self.allocator, node.domainname, node.n_domainname);
        errdefer self.allocator.free(name);
        if (self.types.contains(name)) return error.DuplicateType;
        const base_type = try typeName(self.allocator, node.type_name);
        errdefer self.allocator.free(base_type);
        try self.types.putNoClobber(self.allocator, name, .{
            .allocator = self.allocator,
            .name = name,
            .kind = .domain,
            .base_type = base_type,
            .origin = try self.originAt(0),
        });
    }

    fn applyCreateIndex(self: *Catalog, node_ptr: [*c]pg.PgQuery__IndexStmt) Error!void {
        if (node_ptr == null or node_ptr.*.relation == null) return error.InvalidAst;
        const node = node_ptr.*;
        const index_name = cString(node.idxname) orelse return error.InvalidAst;
        const table_name_value = try relationName(self.allocator, node.relation);
        defer self.allocator.free(table_name_value);
        if (self.indexes.contains(index_name)) return error.DuplicateIndex;
        const table_ptr = self.tables.getPtr(table_name_value) orelse return error.MissingTable;

        var columns: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (columns.items) |column| self.allocator.free(column);
            columns.deinit(self.allocator);
        }
        for (nodeSlice(node.index_params, node.n_index_params)) |param| {
            if (param.*.node_case != pg.PG_QUERY__NODE__NODE_INDEX_ELEM) return error.InvalidAst;
            const column = cString(param.*.unnamed_0.index_elem.*.name) orelse return error.InvalidAst;
            if (!table_ptr.columns.contains(column)) return error.MissingColumn;
            try columns.append(self.allocator, try self.allocator.dupe(u8, column));
        }
        const name = try self.allocator.dupe(u8, index_name);
        errdefer self.allocator.free(name);
        const table_name = try self.allocator.dupe(u8, table_name_value);
        errdefer self.allocator.free(table_name);
        const owned_columns = try columns.toOwnedSlice(self.allocator);
        errdefer {
            for (owned_columns) |column| self.allocator.free(column);
            self.allocator.free(owned_columns);
        }
        const method_name = cString(node.access_method) orelse "btree";
        const method = if (method_name.len == 0 or std.mem.eql(u8, method_name, "btree"))
            null
        else
            try self.allocator.dupe(u8, method_name);
        errdefer freeOptional(self.allocator, method);
        const predicate = if (node.where_clause == null) null else try self.indexPredicateText();
        errdefer freeOptional(self.allocator, predicate);
        try self.indexes.putNoClobber(self.allocator, name, .{
            .allocator = self.allocator,
            .name = name,
            .table_name = table_name,
            .columns = owned_columns,
            .unique = node.unique != 0,
            .method = method,
            .predicate = predicate,
            .origin = try self.originAt(node.relation.*.location),
        });
    }

    fn applyCreateView(self: *Catalog, node_ptr: [*c]pg.PgQuery__ViewStmt, raw: [*c]pg.PgQuery__RawStmt) Error!void {
        if (node_ptr == null or node_ptr.*.view == null or node_ptr.*.query == null)
            return error.InvalidAst;
        const node = node_ptr.*;
        if (node.replace != 0 or node.query.*.node_case != pg.PG_QUERY__NODE__NODE_SELECT_STMT)
            return error.UnsupportedStatement;
        const view_name = try relationName(self.allocator, node.view);
        defer self.allocator.free(view_name);
        if (self.tables.contains(view_name)) return error.DuplicateTable;
        const select = node.query.*.unnamed_0.select_stmt;
        if (select == null or select.*.op != pg.PG_QUERY__SET_OPERATION__SETOP_NONE)
            return error.UnsupportedStatement;

        var bindings: std.ArrayList(ViewBinding) = .empty;
        defer bindings.deinit(self.allocator);
        for (nodeSlice(select.*.from_clause, select.*.n_from_clause)) |from|
            try self.collectViewBindings(&bindings, from, false);
        const targets = nodeSlice(select.*.target_list, select.*.n_target_list);
        const aliases = nodeSlice(node.aliases, node.n_aliases);
        if (aliases.len != 0 and aliases.len != targets.len) return error.InvalidAst;

        var view: Table = .{
            .allocator = self.allocator,
            .name = try self.allocator.dupe(u8, view_name),
            .is_view = true,
            .origin = try self.originAt(node.view.*.location),
        };
        errdefer view.deinit();
        view.definition = try self.statementText(raw);
        for (targets, 0..) |target_node, index| {
            const target = resTarget(target_node) orelse return error.InvalidAst;
            const source = try resolveViewColumn(bindings.items, target.val);
            const result_name = if (aliases.len != 0)
                nodeString(aliases[index]) orelse return error.InvalidAst
            else
                viewResultName(target) orelse return error.InvalidAst;
            try addCopiedColumn(&view, result_name, source.column, source.nullable);
        }
        if (view.columns.count() == 0) return error.InvalidAst;
        try self.tables.putNoClobber(self.allocator, view.name, view);
    }

    fn applyAlterTable(self: *Catalog, node_ptr: [*c]pg.PgQuery__AlterTableStmt) Error!void {
        if (node_ptr == null or node_ptr.*.relation == null) return error.InvalidAst;
        const node = node_ptr.*;
        const table_name = try relationName(self.allocator, node.relation);
        defer self.allocator.free(table_name);
        const table_ptr = self.tables.getPtr(table_name) orelse return error.MissingTable;
        for (nodeSlice(node.cmds, node.n_cmds)) |command_node| {
            if (command_node.*.node_case != pg.PG_QUERY__NODE__NODE_ALTER_TABLE_CMD)
                return error.InvalidAst;
            const command = command_node.*.unnamed_0.alter_table_cmd.*;
            if (command.subtype == pg.PG_QUERY__ALTER_TABLE_TYPE__AT_AddColumn) {
                if (command.def == null or command.def.*.node_case != pg.PG_QUERY__NODE__NODE_COLUMN_DEF)
                    return error.InvalidAst;
                try self.addColumn(
                    table_ptr,
                    command.def.*.unnamed_0.column_def,
                    try self.originAt(command.def.*.unnamed_0.column_def.*.location),
                );
            } else if (command.subtype == pg.PG_QUERY__ALTER_TABLE_TYPE__AT_DropColumn) {
                const name = cString(command.name) orelse return error.InvalidAst;
                var removed = table_ptr.columns.fetchOrderedRemove(name) orelse
                    return error.MissingColumn;
                defer freeColumn(table_ptr.allocator, &removed.value);
                try dropColumnConstraints(table_ptr, name);
            } else if (command.subtype == pg.PG_QUERY__ALTER_TABLE_TYPE__AT_AddConstraint) {
                if (command.def == null or command.def.*.node_case != pg.PG_QUERY__NODE__NODE_CONSTRAINT)
                    return error.InvalidAst;
                try self.applyTableConstraint(table_ptr, command.def.*.unnamed_0.constraint, null);
            } else if (command.subtype == pg.PG_QUERY__ALTER_TABLE_TYPE__AT_DropConstraint) {
                const name = cString(command.name) orelse return error.InvalidAst;
                try dropConstraint(table_ptr, name);
            } else if (command.subtype == pg.PG_QUERY__ALTER_TABLE_TYPE__AT_ColumnDefault) {
                const name = cString(command.name) orelse return error.InvalidAst;
                const column = table_ptr.columns.getPtr(name) orelse return error.MissingColumn;
                const default = if (command.def == null) null else try self.alterDefaultText(name);
                freeOptional(table_ptr.allocator, column.default);
                column.default = default;
            } else {
                return error.UnsupportedStatement;
            }
        }
    }

    fn applyDrop(self: *Catalog, node_ptr: [*c]pg.PgQuery__DropStmt) Error!void {
        if (node_ptr == null) return error.InvalidAst;
        const node = node_ptr.*;
        for (nodeSlice(node.objects, node.n_objects)) |object| {
            if (node.remove_type == pg.PG_QUERY__OBJECT_TYPE__OBJECT_TYPE or
                node.remove_type == pg.PG_QUERY__OBJECT_TYPE__OBJECT_DOMAIN)
            {
                if (object.*.node_case != pg.PG_QUERY__NODE__NODE_TYPE_NAME) return error.InvalidAst;
                const type_name_ptr = object.*.unnamed_0.type_name;
                if (type_name_ptr == null) return error.InvalidAst;
                const qualified = try qualifiedNodeName(
                    self.allocator,
                    type_name_ptr.*.names,
                    type_name_ptr.*.n_names,
                );
                defer self.allocator.free(qualified);
                var removed = self.types.fetchOrderedRemove(qualified) orelse return error.MissingType;
                removed.value.deinit();
                continue;
            }
            if (node.remove_type == pg.PG_QUERY__OBJECT_TYPE__OBJECT_SCHEMA) {
                const name = nodeString(object) orelse return error.InvalidAst;
                const removed = self.schemas.fetchOrderedRemove(name) orelse {
                    if (node.missing_ok != 0) continue;
                    return error.MissingType;
                };
                self.allocator.free(removed.key);
                continue;
            }
            if (object.*.node_case != pg.PG_QUERY__NODE__NODE_LIST) return error.InvalidAst;
            const list = object.*.unnamed_0.list.*;
            if (list.n_items == 0) return error.InvalidAst;
            const name = nodeString(list.items[list.n_items - 1]) orelse return error.InvalidAst;
            if (node.remove_type == pg.PG_QUERY__OBJECT_TYPE__OBJECT_TABLE or
                node.remove_type == pg.PG_QUERY__OBJECT_TYPE__OBJECT_VIEW)
            {
                var removed = self.tables.fetchOrderedRemove(name) orelse
                    return error.MissingTable;
                if ((node.remove_type == pg.PG_QUERY__OBJECT_TYPE__OBJECT_VIEW) != removed.value.is_view) {
                    try self.tables.putNoClobber(self.allocator, removed.value.name, removed.value);
                    return error.MissingTable;
                }
                try self.removeIndexesForTable(name);
                removed.value.deinit();
            } else if (node.remove_type == pg.PG_QUERY__OBJECT_TYPE__OBJECT_INDEX) {
                var removed = self.indexes.fetchOrderedRemove(name) orelse
                    return error.MissingIndex;
                removed.value.deinit();
            } else {
                return error.UnsupportedStatement;
            }
        }
    }

    fn applyRename(self: *Catalog, node_ptr: [*c]pg.PgQuery__RenameStmt) Error!void {
        if (node_ptr == null or node_ptr.*.relation == null) return error.InvalidAst;
        const node = node_ptr.*;
        const table_name = try relationName(self.allocator, node.relation);
        defer self.allocator.free(table_name);
        const new_name = cString(node.newname) orelse return error.InvalidAst;
        if (new_name.len == 0) return error.InvalidAst;
        if (node.rename_type == pg.PG_QUERY__OBJECT_TYPE__OBJECT_TABLE) {
            try self.renameTable(table_name, new_name);
        } else if (node.rename_type == pg.PG_QUERY__OBJECT_TYPE__OBJECT_COLUMN) {
            const old_name = cString(node.subname) orelse return error.InvalidAst;
            if (old_name.len == 0) return error.InvalidAst;
            try self.renameColumn(table_name, old_name, new_name);
        } else {
            return error.UnsupportedStatement;
        }
    }

    fn removeIndexesForTable(self: *Catalog, table_name: []const u8) Error!void {
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(self.allocator);
        var indexes = self.indexes.iterator();
        while (indexes.next()) |entry| {
            if (std.mem.eql(u8, entry.value_ptr.table_name, table_name))
                try names.append(self.allocator, entry.key_ptr.*);
        }
        for (names.items) |name| {
            var removed = self.indexes.fetchOrderedRemove(name) orelse continue;
            removed.value.deinit();
        }
    }

    fn renameTable(self: *Catalog, old_name: []const u8, new_name: []const u8) Error!void {
        if (self.tables.contains(new_name)) return error.DuplicateTable;
        const owned_name = try self.allocator.dupe(u8, new_name);
        errdefer self.allocator.free(owned_name);
        var removed = self.tables.fetchOrderedRemove(old_name) orelse return error.MissingTable;
        self.allocator.free(removed.value.name);
        removed.value.name = owned_name;
        try self.tables.putNoClobber(self.allocator, owned_name, removed.value);

        var indexes = self.indexes.iterator();
        while (indexes.next()) |entry| {
            if (!std.mem.eql(u8, entry.value_ptr.table_name, old_name)) continue;
            const replacement = try self.allocator.dupe(u8, new_name);
            self.allocator.free(entry.value_ptr.table_name);
            entry.value_ptr.table_name = replacement;
        }
        // References follow the renamed table, as they do in the database.
        for (self.tables.values()) |*referencing| {
            for (referencing.foreign_keys.items) |*key| {
                if (!std.mem.eql(u8, key.referenced_table, old_name)) continue;
                const replacement = try self.allocator.dupe(u8, new_name);
                self.allocator.free(key.referenced_table);
                key.referenced_table = replacement;
            }
        }
    }

    fn renameColumn(
        self: *Catalog,
        table_name: []const u8,
        old_name: []const u8,
        new_name: []const u8,
    ) Error!void {
        const table_ptr = self.tables.getPtr(table_name) orelse return error.MissingTable;
        if (table_ptr.columns.contains(new_name)) return error.DuplicateColumn;
        const position = table_ptr.columns.getIndex(old_name) orelse return error.MissingColumn;
        const owned_name = try self.allocator.dupe(u8, new_name);
        errdefer self.allocator.free(owned_name);
        // Renaming keeps the column's position, as the database does, so the
        // map is rebuilt in order; every allocation happens before mutation.
        var renamed: std.StringArrayHashMapUnmanaged(Column) = .empty;
        try renamed.ensureTotalCapacity(self.allocator, table_ptr.columns.count());
        for (table_ptr.columns.values(), 0..) |column, index| {
            var copy = column;
            if (index == position) copy.name = owned_name;
            renamed.putAssumeCapacityNoClobber(copy.name, copy);
        }
        self.allocator.free(table_ptr.columns.values()[position].name);
        table_ptr.columns.deinit(self.allocator);
        table_ptr.columns = renamed;

        var indexes = self.indexes.iterator();
        while (indexes.next()) |entry| {
            if (!std.mem.eql(u8, entry.value_ptr.table_name, table_name)) continue;
            try self.renameIn(entry.value_ptr.columns, old_name, new_name);
            const predicate = entry.value_ptr.predicate orelse continue;
            if (!mentionsIdentifier(predicate, old_name)) continue;
            const replacement = try renameIdentifier(self.allocator, predicate, old_name, new_name);
            self.allocator.free(predicate);
            entry.value_ptr.predicate = replacement;
        }
        for (table_ptr.unique_constraints.items) |*constraint| try self.renameIn(constraint.columns, old_name, new_name);
        for (table_ptr.foreign_keys.items) |*key| try self.renameIn(key.columns, old_name, new_name);
        for (self.tables.values()) |*referencing| {
            for (referencing.foreign_keys.items) |*key| {
                if (std.mem.eql(u8, key.referenced_table, table_name))
                    try self.renameIn(key.referenced_columns, old_name, new_name);
            }
        }
        for (table_ptr.checks.items) |*check| {
            if (!mentionsIdentifier(check.expression, old_name)) continue;
            const replacement = try renameIdentifier(self.allocator, check.expression, old_name, new_name);
            self.allocator.free(check.expression);
            check.expression = replacement;
        }
    }

    fn renameIn(self: *const Catalog, names: [][]const u8, old_name: []const u8, new_name: []const u8) std.mem.Allocator.Error!void {
        for (names) |*name| {
            if (!std.mem.eql(u8, name.*, old_name)) continue;
            const replacement = try self.allocator.dupe(u8, new_name);
            self.allocator.free(name.*);
            name.* = replacement;
        }
    }

    fn collectViewBindings(
        self: *const Catalog,
        bindings: *std.ArrayList(ViewBinding),
        node: [*c]pg.PgQuery__Node,
        nullable: bool,
    ) Error!void {
        if (node == null) return error.InvalidAst;
        switch (node.*.node_case) {
            pg.PG_QUERY__NODE__NODE_RANGE_VAR => {
                const range = node.*.unnamed_0.range_var;
                if (range == null) return error.InvalidAst;
                const name = try relationName(self.allocator, range);
                defer self.allocator.free(name);
                const table_ptr = self.table(name) orelse return error.MissingTable;
                const qualifier_name = cString(range.*.relname) orelse return error.InvalidAst;
                const alias = if (range.*.alias != null) value: {
                    const candidate = cString(range.*.alias.*.aliasname) orelse return error.InvalidAst;
                    break :value if (candidate.len == 0) null else candidate;
                } else null;
                try bindings.append(self.allocator, .{
                    .name = qualifier_name,
                    .alias = alias,
                    .table = table_ptr,
                    .nullable = nullable,
                });
            },
            pg.PG_QUERY__NODE__NODE_JOIN_EXPR => {
                const join = node.*.unnamed_0.join_expr;
                if (join == null) return error.InvalidAst;
                try self.collectViewBindings(
                    bindings,
                    join.*.larg,
                    nullable or join.*.jointype == pg.PG_QUERY__JOIN_TYPE__JOIN_RIGHT or
                        join.*.jointype == pg.PG_QUERY__JOIN_TYPE__JOIN_FULL,
                );
                try self.collectViewBindings(
                    bindings,
                    join.*.rarg,
                    nullable or join.*.jointype == pg.PG_QUERY__JOIN_TYPE__JOIN_LEFT or
                        join.*.jointype == pg.PG_QUERY__JOIN_TYPE__JOIN_FULL,
                );
            },
            else => return error.UnsupportedStatement,
        }
    }

    fn statementRange(self: *const Catalog, raw: [*c]pg.PgQuery__RawStmt) @FieldType(Catalog, "active_statement") {
        const source = self.active_source orelse return null;
        const start: usize = @min(@as(usize, @intCast(@max(raw.*.stmt_location, 0))), source.sql.len);
        // libpg_query reports a length of zero for the last statement: it runs to the end.
        const end: usize = if (raw.*.stmt_len <= 0)
            source.sql.len
        else
            @min(start + @as(usize, @intCast(raw.*.stmt_len)), source.sql.len);
        return .{ .start = start, .end = end };
    }

    /// The source text of `raw`, trimmed, or null without an active source.
    fn statementText(self: *const Catalog, raw: [*c]pg.PgQuery__RawStmt) std.mem.Allocator.Error!?[]const u8 {
        const source = self.active_source orelse return null;
        const range = self.statementRange(raw).?;
        const text = std.mem.trim(u8, source.sql[range.start..range.end], &std.ascii.whitespace);
        if (text.len == 0) return null;
        return try self.allocator.dupe(u8, text);
    }

    fn originAt(self: *const Catalog, raw_offset: c_int) std.mem.Allocator.Error!?Origin {
        const source = self.active_source orelse return null;
        const offset: usize = if (raw_offset < 0) 0 else @min(@as(usize, @intCast(raw_offset)), source.sql.len);
        var line: usize = 1;
        var column: usize = 1;
        for (source.sql[0..offset]) |byte| {
            if (byte == '\n') {
                line += 1;
                column = 1;
            } else column += 1;
        }
        return .{
            .path = try self.allocator.dupe(u8, source.path),
            .revision = if (source.revision) |revision| try self.allocator.dupe(u8, revision) else null,
            .offset = offset,
            .line = line,
            .column = column,
        };
    }
};

fn cloneOrigin(allocator: std.mem.Allocator, value: ?Origin) std.mem.Allocator.Error!?Origin {
    const origin = value orelse return null;
    return .{
        .path = try allocator.dupe(u8, origin.path),
        .revision = if (origin.revision) |revision| try allocator.dupe(u8, revision) else null,
        .offset = origin.offset,
        .line = origin.line,
        .column = origin.column,
    };
}

const ViewBinding = struct {
    name: []const u8,
    alias: ?[]const u8,
    table: *const Table,
    nullable: bool,
};

const ResolvedViewColumn = struct {
    column: *const Column,
    nullable: bool,
};

fn resolveViewColumn(bindings: []const ViewBinding, node: [*c]pg.PgQuery__Node) Error!ResolvedViewColumn {
    if (node == null or node.*.node_case != pg.PG_QUERY__NODE__NODE_COLUMN_REF)
        return error.UnsupportedStatement;
    const reference = node.*.unnamed_0.column_ref;
    if (reference == null or reference.*.n_fields == 0) return error.InvalidAst;
    const fields = nodeSlice(reference.*.fields, reference.*.n_fields);
    const column_name = nodeString(fields[fields.len - 1]) orelse return error.UnsupportedStatement;
    const qualifier = if (fields.len >= 2) nodeString(fields[fields.len - 2]) else null;
    var found: ?ResolvedViewColumn = null;
    for (bindings) |binding| {
        if (qualifier) |name| {
            const alias_match = if (binding.alias) |alias| std.mem.eql(u8, alias, name) else false;
            if (!alias_match and !std.mem.eql(u8, binding.name, name)) continue;
        }
        const column = binding.table.columns.getPtr(column_name) orelse continue;
        if (found != null) return error.InvalidAst;
        found = .{ .column = column, .nullable = column.nullable or binding.nullable };
    }
    return found orelse error.MissingColumn;
}

fn viewResultName(target: *const pg.PgQuery__ResTarget) ?[]const u8 {
    if (cString(target.name)) |name| if (name.len != 0) return name;
    if (target.val == null or target.val.*.node_case != pg.PG_QUERY__NODE__NODE_COLUMN_REF) return null;
    const reference = target.val.*.unnamed_0.column_ref;
    if (reference == null or reference.*.n_fields == 0) return null;
    return nodeString(reference.*.fields[reference.*.n_fields - 1]);
}

fn addCopiedColumn(table: *Table, name_value: []const u8, source: *const Column, nullable: bool) Error!void {
    if (table.columns.contains(name_value)) return error.DuplicateColumn;
    const name = try table.allocator.dupe(u8, name_value);
    errdefer table.allocator.free(name);
    const database_type = try table.allocator.dupe(u8, source.database_type);
    errdefer table.allocator.free(database_type);
    try table.columns.putNoClobber(table.allocator, name, .{
        .name = name,
        .database_type = database_type,
        .array_dimensions = source.array_dimensions,
        .nullable = nullable,
        .primary_key = false,
        .unique = false,
        .origin = try cloneOrigin(table.allocator, source.origin),
    });
}

fn constraintName(constraint: pg.PgQuery__Constraint) ?[]const u8 {
    const name = cString(constraint.conname) orelse return null;
    if (name.len == 0) return null;
    return name;
}

/// Column names of a key list, each of which must exist in `table`.
fn keyColumns(allocator: std.mem.Allocator, table: *const Table, keys: []const [*c]pg.PgQuery__Node) Error![][]const u8 {
    const columns = try nodeStrings(allocator, keys);
    errdefer freeStrings(allocator, columns);
    for (columns) |name| if (!table.columns.contains(name)) return error.MissingColumn;
    return columns;
}

fn nodeStrings(allocator: std.mem.Allocator, nodes: []const [*c]pg.PgQuery__Node) Error![][]const u8 {
    const values = try allocator.alloc([]const u8, nodes.len);
    var copied: usize = 0;
    errdefer {
        for (values[0..copied]) |value| allocator.free(value);
        allocator.free(values);
    }
    for (nodes, values) |node, *destination| {
        destination.* = try allocator.dupe(u8, nodeString(node) orelse return error.InvalidAst);
        copied += 1;
    }
    return values;
}

/// Canonical `(n[,m])` type modifiers. `interval` encodes its field list as a
/// modifier, which is not a precision, so it records none.
fn typeModifiers(allocator: std.mem.Allocator, pointer: [*c]pg.PgQuery__TypeName, name: []const u8) Error!?[]const u8 {
    const modifiers = nodeSlice(pointer.*.typmods, pointer.*.n_typmods);
    if (modifiers.len == 0 or std.mem.eql(u8, name, "interval")) return null;
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    try output.append(allocator, '(');
    for (modifiers, 0..) |modifier, index| {
        if (modifier.*.node_case != pg.PG_QUERY__NODE__NODE_A_CONST) return error.UnsupportedStatement;
        const constant = modifier.*.unnamed_0.a_const;
        if (constant.*.val_case != pg.PG_QUERY__A__CONST__VAL_IVAL) return error.UnsupportedStatement;
        if (index != 0) try output.append(allocator, ',');
        try output.print(allocator, "{d}", .{constant.*.unnamed_0.ival.*.ival});
    }
    try output.append(allocator, ')');
    return try output.toOwnedSlice(allocator);
}

fn nextCode(tokens: *parser.lexer.Lexer) ?parser.lexer.Token {
    while (tokens.next()) |token| switch (token.kind) {
        .line_comment, .block_comment => continue,
        else => return token,
    };
    return null;
}

fn isWord(sql: []const u8, token: parser.lexer.Token, word: []const u8) bool {
    return token.kind == .identifier and std.ascii.eqlIgnoreCase(token.text(sql), word);
}

fn isPunctuation(sql: []const u8, token: parser.lexer.Token, text: []const u8) bool {
    return token.kind == .punctuation and std.mem.eql(u8, token.text(sql), text);
}

/// The catalog name a column token denotes: unquoted names fold to lower case.
fn identifierName(sql: []const u8, token: parser.lexer.Token) []const u8 {
    const text = token.text(sql);
    if (token.kind == .quoted_identifier and text.len >= 2) return text[1 .. text.len - 1];
    return text;
}

const default_terminators = [_][]const u8{
    "constraint", "primary",   "unique",     "check",     "references", "default",
    "collate",    "generated", "deferrable", "initially",
};

/// Collects expression tokens into canonical text: comments dropped, tokens
/// separated by one space except around brackets, commas, dots, and `::`.
/// A CHECK body ends at its closing parenthesis; a default value ends at the
/// next column constraint, comma, or closing parenthesis.
fn collectExpression(
    allocator: std.mem.Allocator,
    sql: []const u8,
    tokens: *parser.lexer.Lexer,
    parenthesized: bool,
) Error![]const u8 {
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    var depth: u32 = 0;
    var previous: ?parser.lexer.Token = null;
    while (nextCode(tokens)) |token| {
        const text = token.text(sql);
        if (token.kind == .punctuation) {
            if (std.mem.eql(u8, text, "(")) depth += 1;
            if (std.mem.eql(u8, text, ")")) {
                if (depth == 0) break;
                depth -= 1;
            }
            if (depth == 0 and !parenthesized and (std.mem.eql(u8, text, ",") or std.mem.eql(u8, text, ";")))
                break;
        }
        if (depth == 0 and !parenthesized and previous != null and token.kind == .identifier) {
            var stop = false;
            for (default_terminators) |word| stop = stop or std.ascii.eqlIgnoreCase(text, word);
            stop = stop or std.ascii.eqlIgnoreCase(text, "null") or std.ascii.eqlIgnoreCase(text, "not");
            if (stop) break;
        }
        if (previous) |before| if (spaceBetween(sql, before, token)) try output.append(allocator, ' ');
        try output.appendSlice(allocator, text);
        previous = token;
    }
    if (output.items.len == 0) return error.InvalidAst;
    return output.toOwnedSlice(allocator);
}

fn spaceBetween(sql: []const u8, before: parser.lexer.Token, after: parser.lexer.Token) bool {
    const left = before.text(sql);
    const right = after.text(sql);
    if (std.mem.eql(u8, left, "(") or std.mem.eql(u8, left, ".") or std.mem.eql(u8, left, "::")) return false;
    if (std.mem.eql(u8, right, ")") or std.mem.eql(u8, right, ",") or std.mem.eql(u8, right, ".") or
        std.mem.eql(u8, right, "::")) return false;
    // A call or type modifier: `now()`, `varchar(3)`. Operator keywords keep their space.
    if (std.mem.eql(u8, right, "(") and before.kind == .quoted_identifier) return false;
    if (std.mem.eql(u8, right, "(") and before.kind == .identifier) {
        for (spaced_keywords) |word| if (std.ascii.eqlIgnoreCase(left, word)) return true;
        return false;
    }
    return true;
}

const spaced_keywords = [_][]const u8{
    "and", "or", "not", "in", "is", "between", "like", "ilike", "when", "then", "else", "case", "select", "exists",
};

fn typeName(allocator: std.mem.Allocator, pointer: [*c]pg.PgQuery__TypeName) Error![]const u8 {
    const parsed = try parsedTypeName(allocator, pointer);
    if (parsed.array_dimensions != 0) {
        allocator.free(parsed.name);
        return error.UnsupportedArrayDimensions;
    }
    return parsed.name;
}

const ParsedTypeName = struct {
    name: []const u8,
    array_dimensions: u8,
};

fn parsedTypeName(allocator: std.mem.Allocator, pointer: [*c]pg.PgQuery__TypeName) Error!ParsedTypeName {
    if (pointer == null or pointer.*.n_names == 0) return error.InvalidAst;
    if (pointer.*.n_array_bounds > 1) return error.UnsupportedArrayDimensions;
    const array_dimensions: u8 = @intCast(pointer.*.n_array_bounds);
    if (pointer.*.n_names == 2) {
        const schema = nodeString(pointer.*.names[0]) orelse return error.InvalidAst;
        if (std.mem.eql(u8, schema, "pg_catalog")) {
            const name = nodeString(pointer.*.names[1]) orelse return error.InvalidAst;
            return .{ .name = try allocator.dupe(u8, name), .array_dimensions = array_dimensions };
        }
    }
    return .{
        .name = try qualifiedNodeName(allocator, pointer.*.names, pointer.*.n_names),
        .array_dimensions = array_dimensions,
    };
}

fn qualifiedNodeName(
    allocator: std.mem.Allocator,
    nodes: [*c][*c]pg.PgQuery__Node,
    count: usize,
) Error![]const u8 {
    if (count == 0) return error.InvalidAst;
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    for (nodeSlice(nodes, count), 0..) |node, index| {
        const part = nodeString(node) orelse return error.InvalidAst;
        if (index != 0) try output.append(allocator, '.');
        try output.appendSlice(allocator, part);
    }
    return output.toOwnedSlice(allocator);
}

fn findEnumInsertion(values: []const []const u8, neighbor: []const u8, after: bool) ?usize {
    for (values, 0..) |value, index| {
        if (std.mem.eql(u8, value, neighbor)) return index + @intFromBool(after);
    }
    return null;
}

fn nodeString(node: [*c]pg.PgQuery__Node) ?[]const u8 {
    if (node == null or node.*.node_case != pg.PG_QUERY__NODE__NODE_STRING) return null;
    return cString(node.*.unnamed_0.string.*.sval);
}

fn resTarget(node: [*c]pg.PgQuery__Node) ?*const pg.PgQuery__ResTarget {
    if (node == null or node.*.node_case != pg.PG_QUERY__NODE__NODE_RES_TARGET) return null;
    return node.*.unnamed_0.res_target;
}

fn cString(value: [*c]u8) ?[]const u8 {
    if (value == null) return null;
    return std.mem.span(value);
}

fn relationName(
    allocator: std.mem.Allocator,
    range: [*c]pg.PgQuery__RangeVar,
) (Error || std.mem.Allocator.Error)![]const u8 {
    if (range == null) return error.InvalidAst;
    const name = cString(range.*.relname) orelse return error.InvalidAst;
    const schema_value = cString(range.*.schemaname) orelse return allocator.dupe(u8, name);
    if (schema_value.len == 0) return allocator.dupe(u8, name);
    const schema = schema_value;
    return std.fmt.allocPrint(allocator, "{s}.{s}", .{ schema, name });
}

fn nodeSlice(value: [*c][*c]pg.PgQuery__Node, len: usize) []const [*c]pg.PgQuery__Node {
    if (len == 0) return &.{};
    return value[0..len];
}

fn rawSlice(value: [*c][*c]pg.PgQuery__RawStmt, len: usize) []const [*c]pg.PgQuery__RawStmt {
    if (len == 0) return &.{};
    return value[0..len];
}

fn freeColumn(allocator: std.mem.Allocator, column: *Column) void {
    if (column.origin) |*origin| origin.deinit(allocator);
    allocator.free(column.name);
    allocator.free(column.database_type);
    freeOptional(allocator, column.type_modifiers);
    freeOptional(allocator, column.default);
    freeOptional(allocator, column.generated);
}

fn freeOptional(allocator: std.mem.Allocator, value: ?[]const u8) void {
    if (value) |text| allocator.free(text);
}

fn dupeOptional(allocator: std.mem.Allocator, value: ?[]const u8) std.mem.Allocator.Error!?[]const u8 {
    const text = value orelse return null;
    return try allocator.dupe(u8, text);
}

fn freeStrings(allocator: std.mem.Allocator, values: [][]const u8) void {
    for (values) |value| allocator.free(value);
    allocator.free(values);
}

fn dupeStrings(allocator: std.mem.Allocator, values: []const []const u8) std.mem.Allocator.Error![][]const u8 {
    const copy = try allocator.alloc([]const u8, values.len);
    var copied: usize = 0;
    errdefer {
        for (copy[0..copied]) |value| allocator.free(value);
        allocator.free(copy);
    }
    for (values, copy) |value, *destination| {
        destination.* = try allocator.dupe(u8, value);
        copied += 1;
    }
    return copy;
}

fn optionalEql(left: ?[]const u8, right: ?[]const u8) bool {
    if (left == null or right == null) return left == null and right == null;
    return std.mem.eql(u8, left.?, right.?);
}

fn stringsEql(left: []const []const u8, right: []const []const u8) bool {
    if (left.len != right.len) return false;
    for (left, right) |a, b| if (!std.mem.eql(u8, a, b)) return false;
    return true;
}

fn listEql(comptime T: type, left: []const T, right: []const T) bool {
    if (left.len != right.len) return false;
    for (left, right) |*a, *b| if (!a.eql(b)) return false;
    return true;
}

fn containsString(values: []const []const u8, value: []const u8) bool {
    for (values) |candidate| if (std.mem.eql(u8, candidate, value)) return true;
    return false;
}

/// The table name without its schema, as the database uses it in default
/// constraint names.
fn baseName(name: []const u8) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return name;
    return name[dot + 1 ..];
}

/// Whether `name` is `<table>_<parts joined by _>_<suffix>`, the name the
/// database chooses for an unnamed constraint.
fn isDefaultName(name: []const u8, table: []const u8, parts: []const []const u8, suffix: []const u8) bool {
    var rest = name;
    const base = baseName(table);
    if (!std.mem.startsWith(u8, rest, base)) return false;
    rest = rest[base.len..];
    for (parts) |part| {
        if (!std.mem.startsWith(u8, rest, "_") or !std.mem.startsWith(u8, rest[1..], part)) return false;
        rest = rest[1 + part.len ..];
    }
    return rest.len == suffix.len + 1 and rest[0] == '_' and std.mem.eql(u8, rest[1..], suffix);
}

fn matchesName(explicit: ?[]const u8, name: []const u8, table: []const u8, parts: []const []const u8, suffix: []const u8) bool {
    if (explicit) |value| return std.mem.eql(u8, value, name);
    return isDefaultName(name, table, parts, suffix);
}

/// The first identifier in `expression` naming a column of `table`.
fn firstColumnIn(table: *const Table, expression: []const u8) ?[]const u8 {
    var tokens: parser.lexer.Lexer = .init(expression, .postgres);
    while (tokens.next()) |token| {
        if (token.kind != .identifier and token.kind != .quoted_identifier) continue;
        const name = identifierName(expression, token);
        for (table.columns.keys()) |column| {
            if (std.ascii.eqlIgnoreCase(column, name)) return column;
        }
    }
    return null;
}

fn mentionsIdentifier(expression: []const u8, name: []const u8) bool {
    var tokens: parser.lexer.Lexer = .init(expression, .postgres);
    while (tokens.next()) |token| {
        if (token.kind != .identifier and token.kind != .quoted_identifier) continue;
        if (std.ascii.eqlIgnoreCase(identifierName(expression, token), name)) return true;
    }
    return false;
}

/// `expression` with every identifier token naming `old` replaced by `new`.
fn renameIdentifier(allocator: std.mem.Allocator, expression: []const u8, old: []const u8, new: []const u8) std.mem.Allocator.Error![]const u8 {
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    var copied: usize = 0;
    var tokens: parser.lexer.Lexer = .init(expression, .postgres);
    while (tokens.next()) |token| {
        if (token.kind != .identifier and token.kind != .quoted_identifier) continue;
        if (!std.ascii.eqlIgnoreCase(identifierName(expression, token), old)) continue;
        try output.appendSlice(allocator, expression[copied..token.start]);
        try output.appendSlice(allocator, new);
        copied = token.end;
    }
    try output.appendSlice(allocator, expression[copied..]);
    return output.toOwnedSlice(allocator);
}

/// Removes the constraints that involve `column`, as dropping it does.
fn dropColumnConstraints(table: *Table, column: []const u8) Error!void {
    const allocator = table.allocator;
    var index: usize = table.foreign_keys.items.len;
    while (index > 0) {
        index -= 1;
        if (!containsString(table.foreign_keys.items[index].columns, column)) continue;
        var removed = table.foreign_keys.orderedRemove(index);
        removed.deinit(allocator);
    }
    index = table.unique_constraints.items.len;
    while (index > 0) {
        index -= 1;
        if (!containsString(table.unique_constraints.items[index].columns, column)) continue;
        var removed = table.unique_constraints.orderedRemove(index);
        removed.deinit(allocator);
    }
    index = table.checks.items.len;
    while (index > 0) {
        index -= 1;
        if (!mentionsIdentifier(table.checks.items[index].expression, column)) continue;
        var removed = table.checks.orderedRemove(index);
        removed.deinit(allocator);
    }
}

/// `ALTER TABLE ... DROP CONSTRAINT name`, matching explicit names and the
/// names the database chooses for unnamed constraints.
fn dropConstraint(table: *Table, name: []const u8) Error!void {
    const allocator = table.allocator;
    for (table.foreign_keys.items, 0..) |*value, index| {
        if (!matchesName(value.name, name, table.name, value.columns, "fkey")) continue;
        var removed = table.foreign_keys.orderedRemove(index);
        removed.deinit(allocator);
        return;
    }
    for (table.unique_constraints.items, 0..) |*value, index| {
        if (!matchesName(value.name, name, table.name, value.columns, "key")) continue;
        var removed = table.unique_constraints.orderedRemove(index);
        removed.deinit(allocator);
        return;
    }
    for (table.checks.items, 0..) |*value, index| {
        const matched = if (value.name) |explicit|
            std.mem.eql(u8, explicit, name)
        else if (firstColumnIn(table, value.expression)) |column|
            isDefaultName(name, table.name, &.{column}, "check")
        else
            isDefaultName(name, table.name, &.{}, "check");
        if (!matched) continue;
        var removed = table.checks.orderedRemove(index);
        removed.deinit(allocator);
        return;
    }
    if (isDefaultName(name, table.name, &.{}, "pkey")) {
        var found = false;
        for (table.columns.values()) |*column| {
            if (!column.primary_key) continue;
            column.primary_key = false;
            column.unique = false;
            found = true;
        }
        if (found) return;
    }
    for (table.columns.values()) |*column| {
        if (!column.unique or column.primary_key) continue;
        if (!isDefaultName(name, table.name, &.{column.name}, "key")) continue;
        column.unique = false;
        return;
    }
    return error.MissingConstraint;
}
