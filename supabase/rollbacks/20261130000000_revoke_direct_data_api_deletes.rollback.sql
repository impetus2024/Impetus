-- Rollback for supabase/migrations/20261130000000_revoke_direct_data_api_deletes.sql
--
-- NOT a migration. Run manually, as the same role that ran the migration
-- (postgres), and only after explicit approval for the target database.
--
-- Restores exactly the DELETE/TRUNCATE entries the migration removed, from
-- private.direct_delete_acl_snapshot_20261130, with the original grantor and
-- grant option. It never grants anything that was not in the snapshot.
--
-- It refuses (raises, changes nothing) when:
--   * the server is not PostgreSQL 17;
--   * the snapshot or the state function is missing;
--   * the rollback was already applied;
--   * any snapshotted relation was dropped, dropped and recreated (new OID),
--     or renamed;
--   * any ACL on the snapshotted relations, or any public/global default ACL,
--     changed since the migration (drift);
--   * an original grantor cannot be used through SET ROLE;
--   * a restored entry does not come back exactly (grantor included);
--   * the final state is not identical to the snapshot.

do $rollback$
declare
  v_old_search_path text := current_setting('search_path');
  v_runner          text := current_user;
  v_live_schema     text;
  v_live_name       text;
  v_by_name         oid;
  v_relkind         "char";
  v_relowner        oid;
  v_comment         text;
  v_diff            text;
  v_count           bigint;
  r                 record;
begin
  if current_setting('server_version_num')::int not between 170000 and 179999 then
    raise exception 'Verified for PostgreSQL 17 only; server is %.',
      current_setting('server_version');
  end if;

  perform set_config('search_path', 'pg_catalog, pg_temp', true);

  if to_regclass('private.direct_delete_acl_snapshot_20261130') is null then
    raise exception 'Refusing rollback: snapshot table private.direct_delete_acl_snapshot_20261130 not found.';
  end if;
  if to_regprocedure('private.direct_delete_acl_state_20261130()') is null then
    raise exception 'Refusing rollback: function private.direct_delete_acl_state_20261130() not found.';
  end if;

  -- R1. Every snapshotted relation must still be the same relation (same OID,
  --     same schema and name). Refuse on drop, drop and recreate, or rename.
  --     Then pin it until commit and re-resolve the name.
  for r in
    select distinct relation_oid, schema_name, object_name
    from private.direct_delete_acl_snapshot_20261130
    where object_kind = 'table'
    order by relation_oid
  loop
    select n.nspname, c.relname, c.relkind, c.relowner
    into v_live_schema, v_live_name, v_relkind, v_relowner
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    where c.oid = r.relation_oid;

    if not found then
      v_by_name := to_regclass(format('%I.%I', r.schema_name, r.object_name));
      if v_by_name is not null then
        raise exception 'Refusing rollback: %.% was dropped and recreated (original oid %, current oid %). Permissions will not be restored to the replacement.',
          r.schema_name, r.object_name, r.relation_oid, v_by_name;
      end if;
      raise exception 'Refusing rollback: %.% (oid %) no longer exists.',
        r.schema_name, r.object_name, r.relation_oid;
    end if;

    if (v_live_schema, v_live_name) is distinct from (r.schema_name, r.object_name) then
      raise exception 'Refusing rollback: oid % was %.%, is now %.%.',
        r.relation_oid, r.schema_name, r.object_name, v_live_schema, v_live_name;
    end if;

    -- LOCK TABLE is not supported for foreign tables; a no-op COMMENT pins them.
    if v_relkind = 'f' then
      if not pg_has_role(current_user, v_relowner, 'USAGE') then
        raise exception 'Refusing rollback: cannot pin foreign table %.% (oid %); % does not own it.',
          r.schema_name, r.object_name, r.relation_oid, current_user;
      end if;
      v_comment := obj_description(r.relation_oid, 'pg_class');
      execute format('comment on foreign table %I.%I is %s',
        r.schema_name, r.object_name, coalesce(quote_literal(v_comment), 'NULL'));
      if obj_description(r.relation_oid, 'pg_class') is distinct from v_comment then
        raise exception 'Refusing rollback: pinning changed the comment on oid %.', r.relation_oid;
      end if;
    else
      execute format('lock table %I.%I in access share mode', r.schema_name, r.object_name);
    end if;

    if to_regclass(format('%I.%I', r.schema_name, r.object_name)) is distinct from r.relation_oid then
      raise exception 'Refusing rollback: %.% changed identity during rollback (expected oid %).',
        r.schema_name, r.object_name, r.relation_oid;
    end if;
  end loop;

  -- R2. Current state, scoped to the snapshotted relations (by OID) plus all
  --     public/global default ACLs.
  create temp table _ddd_cur on commit drop as
  select st.*
  from private.direct_delete_acl_state_20261130() st
  where st.object_kind = 'default'
     or st.relation_oid in (select relation_oid
                            from private.direct_delete_acl_snapshot_20261130
                            where object_kind = 'table');

  -- R2a. Already rolled back?
  select count(*) into v_count
  from (
    (select object_kind, relation_oid, schema_name, object_name, defacl_role,
            grantee, privilege_type, is_grantable, grantor
     from private.direct_delete_acl_snapshot_20261130
     except all
     select * from _ddd_cur)
    union all
    (select * from _ddd_cur
     except all
     select object_kind, relation_oid, schema_name, object_name, defacl_role,
            grantee, privilege_type, is_grantable, grantor
     from private.direct_delete_acl_snapshot_20261130)
  ) d;
  if v_count = 0 then
    raise exception 'Refusing rollback: ACL state already equals the snapshot (rollback already applied).';
  end if;

  -- R2b. Drift: current state must equal the snapshot minus the footprint.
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
    )
    (select 'missing' as side, m.* from (select * from expected except all select * from _ddd_cur) m)
    union all
    (select 'extra', x.* from (select * from _ddd_cur except all select * from expected) x)
  ) d;
  if v_diff is not null then
    raise exception E'Refusing rollback: ACL drift since migration:\n  %', v_diff;
  end if;

  -- R3. Restore table entries, each as its original grantor, then check that
  --     the exact entry (grantor included) exists on the original OID.
  --     PG17 only warns when GRANT does nothing, so the check is required.
  for r in
    select *
    from private.direct_delete_acl_snapshot_20261130
    where in_footprint
      and object_kind = 'table'
    order by id
  loop
    if r.grantor <> v_runner and not pg_has_role(session_user, r.grantor, 'SET') then
      raise exception 'Refusing rollback: session user % cannot SET ROLE % for oid % (%.%).',
        session_user, r.grantor, r.relation_oid, r.schema_name, r.object_name;
    end if;

    if r.grantor <> v_runner then
      execute format('set local role %I', r.grantor);
    end if;
    -- The name is safe here: R1 proved name -> relation_oid and pinned it.
    execute format('grant %s on table %I.%I to %s%s',
      r.privilege_type, r.schema_name, r.object_name,
      case when r.grantee = 'PUBLIC' then 'public' else quote_ident(r.grantee) end,
      case when r.is_grantable then ' with grant option' else '' end);
    if r.grantor <> v_runner then
      -- Never RESET ROLE: it returns to the connection-time role.
      execute format('set local role %I', v_runner);
    end if;

    if not exists (
      select 1
      from private.direct_delete_acl_state_20261130() st
      where st.object_kind    = 'table'
        and st.relation_oid   = r.relation_oid
        and st.grantee        = r.grantee
        and st.privilege_type = r.privilege_type
        and st.is_grantable   = r.is_grantable
        and st.grantor        = r.grantor
    ) then
      raise exception 'Rollback could not reproduce % to % (grantor %, grantable %) on oid %.',
        r.privilege_type, r.grantee, r.grantor, r.is_grantable, r.relation_oid;
    end if;
  end loop;

  -- R4. Restore default ACL entries.
  for r in
    select *
    from private.direct_delete_acl_snapshot_20261130
    where in_footprint
      and object_kind = 'default'
    order by id
  loop
    if not pg_has_role(v_runner, r.defacl_role, 'MEMBER') then
      raise exception 'Refusing rollback: % is not a member of %; cannot restore its default ACL.',
        v_runner, r.defacl_role;
    end if;

    execute format('alter default privileges for role %I in schema %I grant %s on tables to %s%s',
      r.defacl_role, r.schema_name, r.privilege_type,
      case when r.grantee = 'PUBLIC' then 'public' else quote_ident(r.grantee) end,
      case when r.is_grantable then ' with grant option' else '' end);

    if not exists (
      select 1
      from private.direct_delete_acl_state_20261130() st
      where st.object_kind    = 'default'
        and st.schema_name    = r.schema_name
        and st.defacl_role    = r.defacl_role
        and st.grantee        = r.grantee
        and st.privilege_type = r.privilege_type
        and st.is_grantable   = r.is_grantable
        and st.grantor        = r.grantor
    ) then
      raise exception 'Rollback could not reproduce default ACL % to % for role % in schema %.',
        r.privilege_type, r.grantee, r.defacl_role, r.schema_name;
    end if;
  end loop;

  -- R5. Final: state must equal the complete snapshot, both directions,
  --     relation OID included.
  select string_agg(format('%s %s oid=%s %s.%s defacl_role=%s %s to %s grantable=%s by %s',
           d.side, d.object_kind, d.relation_oid, d.schema_name, d.object_name,
           d.defacl_role, d.privilege_type, d.grantee, d.is_grantable, d.grantor), E'\n  ')
  into v_diff
  from (
    with cur as (
      select st.*
      from private.direct_delete_acl_state_20261130() st
      where st.object_kind = 'default'
         or st.relation_oid in (select relation_oid
                                from private.direct_delete_acl_snapshot_20261130
                                where object_kind = 'table')
    ),
    snap as (
      select object_kind, relation_oid, schema_name, object_name, defacl_role,
             grantee, privilege_type, is_grantable, grantor
      from private.direct_delete_acl_snapshot_20261130
    )
    (select 'missing_vs_original' as side, m.* from (select * from snap except all select * from cur) m)
    union all
    (select 'extra_vs_original', x.* from (select * from cur except all select * from snap) x)
  ) d;
  if v_diff is not null then
    raise exception E'Rollback result differs from original ACL state:\n  %', v_diff;
  end if;

  select count(*) into v_count
  from private.direct_delete_acl_snapshot_20261130 where in_footprint;
  raise notice 'Restored % DELETE/TRUNCATE entries; ACL state equals the snapshot.', v_count;

  perform set_config('search_path', v_old_search_path, true);
end
$rollback$;

-- ---------------------------------------------------------------------------
-- Read-only verification (run any time after the rollback).
--
-- V-R1. Replaced or missing relations (must return 0 rows):
--
-- select s.relation_oid as original_oid, s.schema_name, s.object_name,
--        to_regclass(format('%I.%I', s.schema_name, s.object_name)) as current_oid_by_name,
--        c.oid is not null as original_oid_exists
-- from (select distinct relation_oid, schema_name, object_name
--       from private.direct_delete_acl_snapshot_20261130
--       where object_kind = 'table') s
-- left join pg_class c on c.oid = s.relation_oid
-- where c.oid is null
--    or to_regclass(format('%I.%I', s.schema_name, s.object_name)) is distinct from s.relation_oid;
--
-- V-R2. Full ACL diff against the original, keyed by OID (must return 0 rows):
--
-- with cur as (
--   select st.* from private.direct_delete_acl_state_20261130() st
--   where st.object_kind = 'default'
--      or st.relation_oid in (select relation_oid from private.direct_delete_acl_snapshot_20261130
--                             where object_kind = 'table')
-- ), snap as (
--   select object_kind, relation_oid, schema_name, object_name, defacl_role,
--          grantee, privilege_type, is_grantable, grantor
--   from private.direct_delete_acl_snapshot_20261130
-- )
-- (select 'missing_vs_original' as diff, * from (select * from snap except all select * from cur) a)
-- union all
-- (select 'extra_vs_original', * from (select * from cur except all select * from snap) b);
--
-- Monitoring (migration applied): public tables owned by the exempt platform
-- role. Each one gets DELETE/TRUNCATE for anon/authenticated from that role's
-- default ACL and needs a manual revoke (must return 0 rows):
--
-- select c.oid::regclass from pg_class c join pg_namespace n on n.oid = c.relnamespace
-- where n.nspname = 'public' and c.relkind in ('r','p','v','f')
--   and pg_get_userbyid(c.relowner) = 'supabase_admin';
--
-- Cleanup after a verified rollback (only then; the migration refuses to
-- re-run while the snapshot exists):
--
-- drop table private.direct_delete_acl_snapshot_20261130;
-- drop function private.direct_delete_acl_state_20261130();
