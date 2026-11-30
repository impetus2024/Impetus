-- Read-only preflight P1-P9 for 20261130000000_revoke_direct_data_api_deletes.sql
-- Catalog SELECTs only. Run as the role that will run the migration (postgres),
-- e.g. in the Supabase SQL Editor. The transaction is READ ONLY and rolled back.
-- Output: one row per finding: check | status (PASS/FAIL/WARN/INFO) | detail.
-- Any FAIL row means the migration would abort (or must not be run).

begin transaction read only;

with
exposed as (
  select distinct r.oid, r.rolname::text as rolname
  from pg_roles r cross join pg_roles root
  where root.rolname in ('anon', 'authenticated')
    and pg_has_role(root.oid, r.oid, 'MEMBER')
),
rels as (
  select c.oid, n.nspname::text as nsp, c.relname::text as rel, c.relkind, c.relowner
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'public' and c.relkind in ('r', 'p', 'v', 'f')
),
tacl as (
  select r.oid, r.nsp, r.rel, r.relkind,
         case when a.grantee = 0 then 'PUBLIC' else pg_get_userbyid(a.grantee)::text end as grantee,
         a.privilege_type::text as priv, a.is_grantable,
         pg_get_userbyid(a.grantor)::text as grantor, a.grantor as grantor_oid
  from rels r
  cross join lateral aclexplode(coalesce((select relacl from pg_class where oid = r.oid),
                                         acldefault('r', r.relowner))) a
),
dacl as (
  select pg_get_userbyid(d.defaclrole)::text as defacl_role, n.nspname::text as nsp,
         case when a.grantee = 0 then 'PUBLIC' else pg_get_userbyid(a.grantee)::text end as grantee,
         a.privilege_type::text as priv, pg_get_userbyid(a.grantor)::text as grantor
  from pg_default_acl d
  left join pg_namespace n on n.oid = d.defaclnamespace
  cross join lateral aclexplode(d.defaclacl) a
  where d.defaclobjtype = 'r' and (d.defaclnamespace = 0 or n.nspname = 'public')
),
-- Same footprint rule as the migration.
t_footprint as (
  select * from tacl
  where priv in ('DELETE', 'TRUNCATE')
    and grantee in ('PUBLIC', 'anon', 'authenticated')
    and not (nsp = 'public' and rel = 'player_batches' and grantee = 'authenticated' and priv = 'DELETE')
),
d_candidate as (
  select *, (defacl_role = 'supabase_admin' and not pg_has_role(current_user, defacl_role, 'MEMBER')) as platform_exempt
  from dacl
  where priv in ('DELETE', 'TRUNCATE') and grantee in ('PUBLIC', 'anon', 'authenticated')
),
findings (chk, status, detail) as (
  -- P7/P8: identity and version
  select 'P8 version' as chk,
         case when current_setting('server_version_num')::int between 170000 and 179999 then 'PASS' else 'FAIL' end,
         'server_version_num=' || current_setting('server_version_num') || ' (' || current_setting('server_version') || ')'
  union all
  select 'P7 identity',
         case when current_user = 'postgres' then 'PASS' else 'FAIL' end,
         format('current_user=%s session_user=%s current_is_superuser=%s (migration must run as postgres)',
                current_user, session_user, (select rolsuper from pg_roles where rolname = current_user))
  union all
  select 'P7 roles exist',
         case when to_regrole('anon') is not null and to_regrole('authenticated') is not null then 'PASS' else 'FAIL' end,
         'anon and authenticated'
  union all
  select 'P7 snapshot name free',
         case when to_regclass('private.direct_delete_acl_snapshot_20261130') is null
               and to_regprocedure('private.direct_delete_acl_state_20261130()') is null then 'PASS' else 'FAIL' end,
         'private.direct_delete_acl_snapshot_20261130 / private.direct_delete_acl_state_20261130()'
  union all
  select 'P7 private schema',
         case when to_regnamespace('private') is not null and has_schema_privilege(current_user, 'private', 'CREATE') then 'PASS' else 'FAIL' end,
         'schema private exists and current_user can CREATE in it'
  -- 0b: exception relation
  union all
  select 'P6 exception table',
         case when to_regclass('public.player_batches') is not null then 'PASS' else 'FAIL' end,
         'public.player_batches oid=' || coalesce(to_regclass('public.player_batches')::oid::text, 'missing')
  -- P6: RLS on exception table
  union all
  select 'P6 player_batches RLS',
         case when (select relrowsecurity from pg_class where oid = to_regclass('public.player_batches')) then 'PASS' else 'FAIL' end,
         'relrowsecurity=' || coalesce((select relrowsecurity::text from pg_class where oid = to_regclass('public.player_batches')), 'n/a')
  union all
  select 'P6 player_batches policy', 'INFO',
         format('%s [%s] roles=%s using=%s', p.policyname, p.cmd, p.roles::text, left(regexp_replace(coalesce(p.qual, ''), '[[:space:]]+', ' ', 'g'), 160))
  from pg_policies p where p.schemaname = 'public' and p.tablename = 'player_batches'
  -- P1: effective DELETE/TRUNCATE before migration (expected; these get revoked)
  union all
  select 'P1 effective before', 'INFO',
         format('%s %s on %s relations', x.role, p.priv, count(*))
  from rels r
  cross join (values ('public'), ('anon'), ('authenticated')) x(role)
  cross join (values ('DELETE'), ('TRUNCATE')) p(priv)
  where has_table_privilege(x.role, r.oid, p.priv)
  group by x.role, p.priv
  -- P2: footprint entries the migration will revoke, by grantee/priv/grantor
  union all
  select 'P2 table footprint', 'INFO',
         format('%s %s grantor=%s grantable=%s: %s entries', grantee, priv, grantor, is_grantable, count(*))
  from t_footprint group by grantee, priv, grantor, is_grantable
  -- P3: owners of public relations; runner must be able to pin each relation
  union all
  select 'P3 owners', 'INFO',
         format('owner=%s relkind=%s: %s relations', pg_get_userbyid(relowner), relkind, count(*))
  from rels group by relowner, relkind
  union all
  select 'P3 pin (LOCK) privilege', 'FAIL',
         format('%s.%s (relkind %s, owner %s): current_user has no privilege allowing ACCESS SHARE lock',
                nsp, rel, relkind, pg_get_userbyid(relowner))
  from rels
  where relkind <> 'f'
    and not pg_has_role(current_user, relowner, 'USAGE')
    and not (has_table_privilege(current_user, oid, 'SELECT') or has_table_privilege(current_user, oid, 'UPDATE')
             or has_table_privilege(current_user, oid, 'DELETE') or has_table_privilege(current_user, oid, 'TRUNCATE')
             or has_table_privilege(current_user, oid, 'MAINTAIN'))
  -- P4: default ACLs
  union all
  select 'P4 default ACL', 'INFO',
         format('role=%s schema=%s %s to %s (grantor %s)', defacl_role, coalesce(nsp, '<global>'), priv, grantee, grantor)
  from dacl where priv in ('DELETE', 'TRUNCATE')
  union all
  select 'P4 default ACL revocable', 'FAIL',
         format('role=%s %s to %s: %s is not a member, migration cannot revoke it', defacl_role, priv, grantee, current_user)
  from d_candidate where not platform_exempt and not pg_has_role(current_user, defacl_role, 'MEMBER')
  union all
  select 'P4 global default ACL', 'FAIL',
         format('global default ACL of %s grants %s to %s (cannot be revoked per schema)', defacl_role, priv, grantee)
  from d_candidate where not platform_exempt and nsp is null
  union all
  select 'P4 supabase_admin exemption', 'WARN',
         format('kept as-is: role=%s schema=%s %s to %s (affects only future tables created by supabase_admin)',
                defacl_role, coalesce(nsp, '<global>'), priv, grantee)
  from d_candidate where platform_exempt
  union all
  select 'P4 supabase_admin-owned public tables', case when count(*) = 0 then 'PASS' else 'WARN' end,
         count(*) || ' public relations owned by supabase_admin'
  from rels where pg_get_userbyid(relowner) = 'supabase_admin'
  -- P5a: roles anon/authenticated inherit from
  union all
  select 'P5a exposed roles', case when rolname in ('anon', 'authenticated') then 'INFO' else 'WARN' end,
         'anon/authenticated are members of: ' || rolname
  from exposed
  -- P5b (= migration 3a): DELETE/TRUNCATE held by PUBLIC/exposed roles outside the revoke scope
  union all
  select 'P5b out-of-scope grant', 'FAIL',
         format('%s.%s: %s to %s (grantor %s) would survive the revoke', t.nsp, t.rel, t.priv, t.grantee, t.grantor)
  from tacl t
  where t.priv in ('DELETE', 'TRUNCATE')
    and (t.grantee = 'PUBLIC' or t.grantee in (select rolname from exposed))
    and t.grantee not in ('PUBLIC', 'anon', 'authenticated')
  union all
  select 'P5b out-of-scope default ACL', 'FAIL',
         format('default ACL role=%s schema=%s: %s to %s would survive', d.defacl_role, coalesce(d.nsp, '<global>'), d.priv, d.grantee)
  from dacl d
  where d.priv in ('DELETE', 'TRUNCATE')
    and d.grantee in (select rolname from exposed)
    and d.grantee not in ('anon', 'authenticated')
  -- P5c: effective privilege through parent roles (not anon/authenticated themselves)
  union all
  select 'P5c inherited effective', 'FAIL',
         format('%s has %s on %s.%s via inheritance', e.rolname, p.priv, r.nsp, r.rel)
  from exposed e
  cross join rels r
  cross join (values ('DELETE'), ('TRUNCATE')) p(priv)
  where e.rolname not in ('anon', 'authenticated')
    and has_table_privilege(e.oid, r.oid, p.priv)
  -- P8 (= migration 3c): grantor reproducibility
  union all
  select 'P8 grantor superuser', 'FAIL',
         format('%s.%s %s to %s: grantor %s is a superuser (cannot be reproduced by rollback)', nsp, rel, priv, grantee, grantor)
  from t_footprint f join pg_roles g on g.oid = f.grantor_oid
  where g.rolsuper
  union all
  select 'P8 grantor settable', 'FAIL',
         format('%s.%s %s to %s: session user %s cannot SET ROLE %s', nsp, rel, priv, grantee, session_user, grantor)
  from t_footprint f join pg_roles g on g.oid = f.grantor_oid
  where not g.rolsuper and f.grantor <> current_user and not pg_has_role(session_user, f.grantor_oid, 'SET')
  -- P9: foreign tables
  union all
  select 'P9 foreign table',
         case when pg_has_role(current_user, r.relowner, 'USAGE') then 'INFO' else 'FAIL' end,
         format('%s.%s owner=%s pinnable=%s server=%s footprint_entries=%s', r.nsp, r.rel, pg_get_userbyid(r.relowner),
                pg_has_role(current_user, r.relowner, 'USAGE'),
                (select s.srvname from pg_foreign_table ft join pg_foreign_server s on s.oid = ft.ftserver where ft.ftrelid = r.oid),
                (select count(*) from t_footprint f where f.oid = r.oid))
  from rels r where r.relkind = 'f'
)
select chk as "check", status, detail
from findings
union all
-- Summary rows: an explicit PASS when a check found nothing to flag.
select s.chk, 'PASS', 'no findings'
from (values ('P3 pin (LOCK) privilege'), ('P4 default ACL revocable'), ('P4 global default ACL'),
             ('P5b out-of-scope grant'), ('P5b out-of-scope default ACL'), ('P5c inherited effective'),
             ('P8 grantor superuser'), ('P8 grantor settable'), ('P9 foreign table')) s(chk)
where not exists (select 1 from findings f where f.chk = s.chk)
union all
select 'VERDICT',
       case when exists (select 1 from findings where status = 'FAIL') then 'FAIL' else 'PASS' end,
       case when exists (select 1 from findings where status = 'FAIL')
            then 'migration would abort or must not run: see FAIL rows'
            else 'no abort condition found' end
order by 1, 2, 3;

rollback;
