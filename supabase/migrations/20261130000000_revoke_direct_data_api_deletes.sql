-- Revoke direct DELETE / TRUNCATE through the Data API.
--
-- Table privileges are checked before RLS. Several RLS policies are FOR ALL,
-- so any role holding DELETE could hard-delete rows its policies let it see.
-- The app never deletes through the RLS client except player batch sync
-- (src/app/centre-admin/players/actions.ts syncPlayerBatches). Every other
-- delete runs through the service role. So this migration:
--
--   * revokes DELETE and TRUNCATE on every public relation from PUBLIC, anon
--     and authenticated, except the one preserved grant
--     `authenticated DELETE on public.player_batches` (still limited by RLS);
--   * revokes the same privileges from the public-schema default ACLs of every
--     role the migration role can administer, so future tables do not get them;
--   * leaves every other grant exactly as it was.
--
-- Safety properties:
--   * One DO block: all or nothing.
--   * PostgreSQL 17 only (GRANT/REVOKE grantor rules and the pg_has_role SET
--     option were verified for 17.6).
--   * The full ACL state (tables by OID, plus default ACLs) is saved to
--     private.direct_delete_acl_snapshot_20261130 before any change. The
--     rollback script (supabase/rollbacks/) restores from that snapshot,
--     with the same grantors, and refuses if a relation was replaced.
--   * Relation identity is pinned for the whole transaction: ACCESS SHARE lock
--     for tables, partitioned tables and views; a no-op COMMENT (which takes
--     ShareUpdateExclusiveLock) for foreign tables, because LOCK TABLE is not
--     supported for foreign tables.
--   * Every revoke is issued as the role recorded as grantor. A role can only
--     revoke grants it made itself.
--   * The migration aborts if any DELETE/TRUNCATE held by PUBLIC, anon,
--     authenticated or a role they inherit from would survive, unless it is
--     one of the named exemptions below.
--
-- Named exemptions (recorded in the snapshot's exempt_reason column):
--   * preserved_exception:  authenticated DELETE on public.player_batches.
--   * platform_default_acl: public-schema default ACLs owned by supabase_admin.
--     The migration role (postgres) is not a member of supabase_admin, so it
--     cannot change them. They only affect tables that supabase_admin creates
--     in public in the future. The migration raises a WARNING listing them.
--     Check for such tables after platform upgrades (see the rollback file's
--     monitoring query).

do $migration$
declare
  c_exception_table       constant text   := 'public.player_batches';
  c_platform_defacl_roles constant text[] := array['supabase_admin'];
  v_old_search_path text := current_setting('search_path');
  v_runner          text := current_user;
  v_exception_oid   oid;
  v_problems        text := '';
  v_diff            text;
  v_comment         text;
  v_count           bigint;
  r                 record;
begin
  -- 0a. Version guard.
  if current_setting('server_version_num')::int not between 170000 and 179999 then
    raise exception 'Verified for PostgreSQL 17 only; server is %.',
      current_setting('server_version');
  end if;

  perform set_config('search_path', 'pg_catalog, pg_temp', true);

  if to_regrole('anon') is null or to_regrole('authenticated') is null then
    raise exception 'Roles anon and authenticated must exist.';
  end if;

  if to_regclass('private.direct_delete_acl_snapshot_20261130') is not null then
    raise exception 'private.direct_delete_acl_snapshot_20261130 already exists. The migration was already applied, or a rollback was not cleaned up.';
  end if;

  -- 0b. The preserved exception is identified by OID, never by name.
  v_exception_oid := to_regclass(c_exception_table);
  if v_exception_oid is null then
    raise exception '% not found.', c_exception_table;
  end if;

  -- 0c. ACL state reader. Tables are keyed by relation OID; default ACL rows
  --     have relation_oid NULL and schema_name NULL for global defaults.
  execute $fn$
    create or replace function private.direct_delete_acl_state_20261130()
    returns table (
      object_kind    text,
      relation_oid   oid,
      schema_name    text,
      object_name    text,
      defacl_role    text,
      grantee        text,
      privilege_type text,
      is_grantable   boolean,
      grantor        text
    )
    language sql
    stable
    set search_path = ''
    as $body$
      select 'table'::text,
             c.oid,
             n.nspname::text,
             c.relname::text,
             null::text,
             case when a.grantee = 0 then 'PUBLIC'
                  else pg_catalog.pg_get_userbyid(a.grantee)::text end,
             a.privilege_type::text,
             a.is_grantable,
             pg_catalog.pg_get_userbyid(a.grantor)::text
      from pg_catalog.pg_class c
      join pg_catalog.pg_namespace n on n.oid = c.relnamespace
      cross join lateral pg_catalog.aclexplode(
        coalesce(c.relacl, pg_catalog.acldefault('r', c.relowner))) a
      where n.nspname = 'public'
        and c.relkind in ('r', 'p', 'v', 'f')
      union all
      select 'default'::text,
             null::oid,
             n.nspname::text,
             null::text,
             pg_catalog.pg_get_userbyid(d.defaclrole)::text,
             case when a.grantee = 0 then 'PUBLIC'
                  else pg_catalog.pg_get_userbyid(a.grantee)::text end,
             a.privilege_type::text,
             a.is_grantable,
             pg_catalog.pg_get_userbyid(a.grantor)::text
      from pg_catalog.pg_default_acl d
      left join pg_catalog.pg_namespace n on n.oid = d.defaclnamespace
      cross join lateral pg_catalog.aclexplode(d.defaclacl) a
      where d.defaclobjtype = 'r'
        and (d.defaclnamespace = 0 or n.nspname = 'public')
    $body$
  $fn$;
  revoke all on function private.direct_delete_acl_state_20261130() from public, anon, authenticated;

  -- 1. Roles whose privileges anon or authenticated can use: themselves plus
  --    every role they belong to, directly or transitively.
  create temp table _ddd_exposed on commit drop as
  select distinct r2.rolname::text as rolname
  from pg_roles r2
  cross join pg_roles root
  where root.rolname in ('anon', 'authenticated')
    and pg_has_role(root.oid, r2.oid, 'MEMBER');

  -- 1b. Pin the identity of every public relation until commit.
  --     r/p/v: ACCESS SHARE lock. It blocks DROP, ALTER and rename, but not
  --            reads or DML.
  --     f:     LOCK TABLE is not supported for foreign tables. Re-applying the
  --            existing comment takes ShareUpdateExclusiveLock, which also
  --            blocks DROP, ALTER and rename, does not block reads or DML, and
  --            does not contact the remote server.
  --     Then re-resolve name to OID. A swap between lookup and pin raises, and
  --     the whole block rolls back.
  --     No relation lock blocks a concurrent GRANT or REVOKE. The OID-keyed
  --     diff in step 6 catches those.
  for r in
    select c.oid, n.nspname, c.relname, c.relkind, c.relowner
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public'
      and c.relkind in ('r', 'p', 'v', 'f')
    order by c.oid
  loop
    if r.relkind = 'f' then
      if not pg_has_role(current_user, r.relowner, 'USAGE') then
        raise exception 'Cannot pin foreign table %.% (oid %): % does not own it (owner %).',
          r.nspname, r.relname, r.oid, current_user, pg_get_userbyid(r.relowner);
      end if;
      v_comment := obj_description(r.oid, 'pg_class');
      execute format('comment on foreign table %I.%I is %s',
        r.nspname, r.relname, coalesce(quote_literal(v_comment), 'NULL'));
      if obj_description(r.oid, 'pg_class') is distinct from v_comment then
        raise exception 'Pinning changed the comment on oid %.', r.oid;
      end if;
    else
      execute format('lock table %I.%I in access share mode', r.nspname, r.relname);
    end if;

    if to_regclass(format('%I.%I', r.nspname, r.relname)) is distinct from r.oid then
      raise exception 'Relation %.% changed identity while pinning (expected oid %).',
        r.nspname, r.relname, r.oid;
    end if;
  end loop;

  -- 2. Snapshot of the complete ACL state before any change.
  create table private.direct_delete_acl_snapshot_20261130 (
    id             bigint generated always as identity primary key,
    object_kind    text    not null check (object_kind in ('table', 'default')),
    relation_oid   oid,
    schema_name    text,
    object_name    text,
    defacl_role    text,
    grantee        text    not null,
    privilege_type text    not null,
    is_grantable   boolean not null,
    grantor        text    not null,
    in_footprint   boolean not null,
    exempt_reason  text check (exempt_reason in ('preserved_exception', 'platform_default_acl')),
    captured_at    timestamptz not null default now(),
    constraint relation_oid_iff_table
      check ((object_kind = 'table') = (relation_oid is not null)),
    constraint footprint_not_exempt
      check (not (in_footprint and exempt_reason is not null))
  );
  revoke all on table private.direct_delete_acl_snapshot_20261130 from public, anon, authenticated;

  insert into private.direct_delete_acl_snapshot_20261130
    (object_kind, relation_oid, schema_name, object_name, defacl_role,
     grantee, privilege_type, is_grantable, grantor, in_footprint, exempt_reason)
  select x.object_kind, x.relation_oid, x.schema_name, x.object_name, x.defacl_role,
         x.grantee, x.privilege_type, x.is_grantable, x.grantor,
         x.candidate and x.exempt is null,
         case when x.candidate then x.exempt end
  from (
    select st.*,
           st.privilege_type in ('DELETE', 'TRUNCATE')
             and st.grantee in ('PUBLIC', 'anon', 'authenticated') as candidate,
           case
             when st.object_kind = 'table'
              and st.relation_oid = v_exception_oid
              and st.grantee = 'authenticated'
              and st.privilege_type = 'DELETE'
               then 'preserved_exception'
             when st.object_kind = 'default'
              and st.defacl_role = any (c_platform_defacl_roles)
              and not pg_has_role(v_runner, st.defacl_role, 'MEMBER')
               then 'platform_default_acl'
           end as exempt
    from private.direct_delete_acl_state_20261130() st
  ) x;

  -- 3a. DELETE/TRUNCATE held by PUBLIC or any exposed role that this migration
  --     neither removes nor exempts by name: abort.
  for r in
    select s.*
    from private.direct_delete_acl_snapshot_20261130 s
    where s.privilege_type in ('DELETE', 'TRUNCATE')
      and (s.grantee = 'PUBLIC' or s.grantee in (select rolname from _ddd_exposed))
      and not s.in_footprint
      and s.exempt_reason is null
  loop
    v_problems := v_problems || format(
      E'\n  %s %s (oid %s): %s to %s (grantor %s) is outside the revoke scope',
      r.object_kind, coalesce(r.schema_name || '.' || r.object_name, r.defacl_role),
      r.relation_oid, r.privilege_type, r.grantee, r.grantor);
  end loop;

  -- 3b. A global default ACL cannot be revoked per schema: abort.
  for r in
    select s.*
    from private.direct_delete_acl_snapshot_20261130 s
    where s.in_footprint
      and s.object_kind = 'default'
      and s.schema_name is null
  loop
    v_problems := v_problems || format(
      E'\n  global default ACL of %s grants %s to %s',
      r.defacl_role, r.privilege_type, r.grantee);
  end loop;

  -- 3c. Reversibility: every removed entry must be revocable now and
  --     re-grantable later under its original grantor.
  for r in
    select s.*, g.rolsuper as grantor_is_superuser
    from private.direct_delete_acl_snapshot_20261130 s
    join pg_roles g on g.rolname = s.grantor
    where s.in_footprint
  loop
    if r.object_kind = 'table' then
      if r.grantor_is_superuser then
        v_problems := v_problems || format(
          E'\n  %s.%s %s to %s: grantor %s is a superuser (cannot be reproduced)',
          r.schema_name, r.object_name, r.privilege_type, r.grantee, r.grantor);
      elsif r.grantor <> v_runner and not pg_has_role(session_user, r.grantor, 'SET') then
        v_problems := v_problems || format(
          E'\n  %s.%s %s to %s: session user %s cannot SET ROLE %s',
          r.schema_name, r.object_name, r.privilege_type, r.grantee, session_user, r.grantor);
      end if;
    elsif not pg_has_role(v_runner, r.defacl_role, 'MEMBER') then
      v_problems := v_problems || format(
        E'\n  default ACL of %s: %s is not a member', r.defacl_role, v_runner);
    end if;
  end loop;

  if v_problems <> '' then
    raise exception E'Aborting; nothing was changed:%', v_problems;
  end if;

  -- 4. Table revokes: one per footprint entry, issued as its grantor.
  --    RESTRICT (the default): a dependent grant makes REVOKE fail and the
  --    whole block rolls back.
  for r in
    select s.*, n.nspname as live_schema, c.relname as live_name
    from private.direct_delete_acl_snapshot_20261130 s
    left join pg_class c on c.oid = s.relation_oid
    left join pg_namespace n on n.oid = c.relnamespace
    where s.in_footprint
      and s.object_kind = 'table'
    order by s.id
  loop
    if r.live_name is null
       or (r.live_schema, r.live_name) is distinct from (r.schema_name, r.object_name) then
      raise exception 'Relation oid % no longer matches %.%.',
        r.relation_oid, r.schema_name, r.object_name;
    end if;

    if r.grantor <> v_runner then
      execute format('set local role %I', r.grantor);
    end if;
    execute format('revoke %s on table %I.%I from %s',
      r.privilege_type, r.live_schema, r.live_name,
      case when r.grantee = 'PUBLIC' then 'public' else quote_ident(r.grantee) end);
    if r.grantor <> v_runner then
      -- Never RESET ROLE: it returns to the connection-time role.
      execute format('set local role %I', v_runner);
    end if;
  end loop;

  -- 5. Default ACL revokes: one per footprint entry, for its owning role.
  for r in
    select s.*
    from private.direct_delete_acl_snapshot_20261130 s
    where s.in_footprint
      and s.object_kind = 'default'
    order by s.id
  loop
    execute format('alter default privileges for role %I in schema %I revoke %s on tables from %s',
      r.defacl_role, r.schema_name, r.privilege_type,
      case when r.grantee = 'PUBLIC' then 'public' else quote_ident(r.grantee) end);
  end loop;

  -- 6. The new state must equal the snapshot minus the footprint, exactly and
  --    in both directions, relation OID included.
  select string_agg(format('%s %s oid=%s %s.%s defacl_role=%s %s to %s grantable=%s by %s',
           d.side, d.object_kind, d.relation_oid, d.schema_name, d.object_name,
           d.defacl_role, d.privilege_type, d.grantee, d.is_grantable, d.grantor), E'\n  ')
  into v_diff
  from (
    with expected as (
      select object_kind, relation_oid, schema_name, object_name, defacl_role,
             grantee, privilege_type, is_grantable, grantor
      from private.direct_delete_acl_snapshot_20261130
      where not in_footprint
    ),
    actual as (
      select * from private.direct_delete_acl_state_20261130()
    )
    (select 'missing' as side, m.* from (select * from expected except all select * from actual) m)
    union all
    (select 'unexpected', u.* from (select * from actual except all select * from expected) u)
  ) d;

  if v_diff is not null then
    raise exception E'ACL state after revoke differs from expected:\n  %', v_diff;
  end if;

  -- 7. Effective privilege (includes inheritance and PUBLIC) by OID.
  for r in
    select distinct s.relation_oid, x.role_name, p.priv
    from private.direct_delete_acl_snapshot_20261130 s
    cross join (select rolname as role_name from _ddd_exposed
                union all select 'public') x
    cross join (values ('DELETE'), ('TRUNCATE')) p(priv)
    where s.object_kind = 'table'
  loop
    if has_table_privilege(r.role_name, r.relation_oid, r.priv)
       and not (r.relation_oid = v_exception_oid
                and r.role_name = 'authenticated'
                and r.priv = 'DELETE') then
      raise exception '% still has % on oid % (%).',
        r.role_name, r.priv, r.relation_oid, r.relation_oid::regclass;
    end if;
  end loop;

  if not has_table_privilege('authenticated', v_exception_oid, 'DELETE') then
    raise exception 'authenticated lost DELETE on % (oid %).', c_exception_table, v_exception_oid;
  end if;

  -- 8. No default ACL may still give DELETE/TRUNCATE to PUBLIC or an exposed
  --    role, except the named platform exemption.
  select count(*) into v_count
  from private.direct_delete_acl_state_20261130() st
  where st.object_kind = 'default'
    and st.privilege_type in ('DELETE', 'TRUNCATE')
    and (st.grantee = 'PUBLIC' or st.grantee in (select rolname from _ddd_exposed))
    and not (st.defacl_role = any (c_platform_defacl_roles)
             and not pg_has_role(v_runner, st.defacl_role, 'MEMBER'));
  if v_count > 0 then
    raise exception '% default ACL entries still grant DELETE/TRUNCATE to exposed roles.', v_count;
  end if;

  -- Report.
  select count(*) into v_count
  from private.direct_delete_acl_snapshot_20261130 where in_footprint;
  raise notice 'Revoked % DELETE/TRUNCATE entries (tables and default ACLs).', v_count;

  for r in
    select defacl_role, schema_name,
           string_agg(privilege_type || ' to ' || grantee, ', ' order by grantee, privilege_type) as privs
    from private.direct_delete_acl_snapshot_20261130
    where exempt_reason = 'platform_default_acl'
    group by defacl_role, schema_name
  loop
    raise warning 'Not changed (role % is not administrable by %): default ACL in schema % grants %. Future tables created by % in public will get these privileges.',
      r.defacl_role, v_runner, r.schema_name, r.privs, r.defacl_role;
  end loop;

  perform set_config('search_path', v_old_search_path, true);
end
$migration$;
