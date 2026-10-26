import 'package:postgres/postgres.dart';

/// Name of the table that records the applied room schema versions.
const String kSchemaVersionTable = 'room_schema_migrations';

/// One versioned, append-only migration of the room database.
class RoomMigration {
  /// Creates a migration.
  const RoomMigration({required this.version, required this.name, required this.statements});

  /// Version number (ascending, starting at 1).
  final int version;

  /// Short human-readable name.
  final String name;

  /// One SQL statement per entry (the extended protocol runs one statement per execute).
  final List<String> statements;
}

/// The released room migrations 1 to 3 ordered by version; never edited, later versions live in `kAllRoomMigrations`.
const List<RoomMigration> kRoomMigrations = [
  RoomMigration(
    version: 1,
    name: 'initial room schema',
    statements: [
      '''
create table if not exists rooms (
  id text primary key,
  kind text not null default 'workspace',
  workspace text,
  title text,
  created timestamptz not null default now()
)''',
      '''
create table if not exists turns (
  id bigserial primary key,
  room_id text not null references rooms(id),
  role text not null,
  voice text,
  model text,
  content text not null,
  created timestamptz not null default now(),
  search tsvector generated always as (to_tsvector('simple', coalesce(content, ''))) stored
)''',
      'create index if not exists turns_room_id_idx on turns (room_id, id)',
      'create index if not exists turns_search_idx on turns using gin (search)',
      '''
create table if not exists turn_summaries (
  id bigserial primary key,
  room_id text not null references rooms(id),
  turn_id bigint not null unique references turns(id),
  consensus text,
  decisions text,
  status text,
  open_points text,
  tags text,
  created timestamptz,
  data text not null default '{}',
  search tsvector generated always as (to_tsvector('simple',
    coalesce(consensus, '') || ' ' || coalesce(decisions, '') || ' ' || coalesce(status, '') || ' ' ||
    coalesce(open_points, '') || ' ' || coalesce(tags, ''))) stored
)''',
      'create index if not exists turn_summaries_room_idx on turn_summaries (room_id, turn_id)',
      'create index if not exists turn_summaries_search_idx on turn_summaries using gin (search)',
      '''
create table if not exists journal (
  id bigserial primary key,
  room_id text not null references rooms(id),
  day date not null,
  content text not null,
  created timestamptz,
  search tsvector generated always as (to_tsvector('simple', coalesce(content, ''))) stored,
  unique (room_id, day)
)''',
      'create index if not exists journal_search_idx on journal using gin (search)',
      '''
create table if not exists artefact_refs (
  id bigserial primary key,
  room_id text,
  turn_id bigint references turns(id),
  kind text,
  ref text,
  content text,
  created timestamptz,
  data text not null default '{}'
)''',
      'create index if not exists artefact_refs_turn_idx on artefact_refs (turn_id, id)',
      '''
create table if not exists actions (
  id bigserial primary key,
  room_id text,
  kind text,
  argv text,
  params text,
  status text not null default 'proposed',
  proposed_by text,
  created timestamptz,
  approved_at timestamptz,
  executed_at timestamptz,
  rejected_at timestamptz,
  exit_code integer,
  output_tail text,
  error text,
  data text not null default '{}'
)''',
      '''
create table if not exists escalation_decisions (
  id bigserial primary key,
  escalation_id text not null unique,
  run_id text,
  category text,
  recommendation text,
  drafted_answer text,
  final_text text,
  final_option text,
  outcome text,
  created timestamptz,
  updated timestamptz,
  data text not null default '{}'
)''',
    ],
  ),
  RoomMigration(
    version: 2,
    name: 'turn state and error',
    statements: [
      "alter table turns add column if not exists state text not null default 'ok'",
      "alter table turns add column if not exists error text not null default ''",
    ],
  ),
  RoomMigration(
    version: 3,
    name: 'turn attachments',
    statements: [
      '''
create table if not exists turn_attachments (
  id bigserial primary key,
  turn_id bigint not null references turns(id),
  mime_type text not null,
  size_bytes integer not null,
  data bytea not null,
  created_at timestamptz not null default now()
)''',
      'create index if not exists turn_attachments_turn_idx on turn_attachments (turn_id, id)',
    ],
  ),
];

/// Migration 4: the additive `room_calls` table of voice call records plus its indexes (no foreign keys).
const RoomMigration kRoomCallRecordsMigration = RoomMigration(
  version: 4,
  name: 'voice call records',
  statements: [
    '''
create table if not exists room_calls (
  id bigserial primary key,
  room_id text not null,
  turn_id bigint,
  voice text not null default '',
  route text not null default '',
  model text not null default '',
  input_tokens integer not null default 0,
  output_tokens integer not null default 0,
  cost_usd double precision,
  duration_ms integer not null default 0,
  error text not null default '',
  request text not null default '',
  created timestamptz not null default now()
)''',
    'create index if not exists room_calls_room_turn_idx on room_calls (room_id, turn_id, id)',
    'create index if not exists room_calls_created_idx on room_calls (created)',
  ],
);

/// Migration 5: the additive `room_manual_tasks` table of manual tasks collected from finished runs.
const RoomMigration kRoomManualTasksMigration = RoomMigration(
  version: 5,
  name: 'manual tasks',
  statements: [
    "create table if not exists room_manual_tasks (id bigserial primary key, run_id text not null, "
        "kind text not null default 'other', target text not null default '', text text not null, "
        "state text not null default 'open', created timestamptz not null default now(), "
        'updated timestamptz not null default now(), unique (run_id, kind, target, text))',
    'create index if not exists room_manual_tasks_state_idx on room_manual_tasks (state, id)',
  ],
);

/// The released room migrations up to version 4: `kRoomMigrations` followed by `kRoomCallRecordsMigration` (kept stable).
const List<RoomMigration> kAllRoomMigrations = [
  ...kRoomMigrations,
  kRoomCallRecordsMigration,
];

/// Every room migration the server applies, in version order: `kAllRoomMigrations` followed by the appended later versions.
const List<RoomMigration> kCurrentRoomMigrations = [
  ...kAllRoomMigrations,
  kRoomManualTasksMigration,
];

/// Creates the version table when missing and applies every pending migration of `kCurrentRoomMigrations` in version
/// order, each in its own transaction; returns the versions applied by this call (empty when the schema is current).
Future<List<int>> applyRoomMigrations(Connection conn) async {
  await conn.execute(
    'create table if not exists $kSchemaVersionTable ('
    'version integer primary key, '
    'name text not null, '
    'applied_at timestamptz not null default now())',
  );
  final rows = await conn.execute('select version from $kSchemaVersionTable');
  final applied = <int>{
    for (final r in rows)
      if (r[0] is num) (r[0] as num).toInt(),
  };
  final pending = [...kCurrentRoomMigrations]..sort((a, b) => a.version.compareTo(b.version));
  final now = <int>[];
  for (final m in pending) {
    if (applied.contains(m.version)) continue;
    await conn.runTx((tx) async {
      for (final statement in m.statements) {
        await tx.execute(statement);
      }
      await tx.execute(
        Sql.named('insert into $kSchemaVersionTable (version, name) values (@v, @n) on conflict (version) do nothing'),
        parameters: {'v': m.version, 'n': m.name},
      );
    });
    now.add(m.version);
  }
  return now;
}
