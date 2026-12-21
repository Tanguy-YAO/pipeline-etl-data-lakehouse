# bronze/kora/kora_tables_loader.py
#
# RÔLE : copie les tables de harmdb (base PostgreSQL du CRM interne KORA)
#        dans Silver, sous le nom silver.kora_<table>.
#
# APPROCHE : même principe que greeno_tables_loader.py
#   - full load de chaque table (volumes faibles, pas de colonne de
#     modification fiable pour un incrémental) ;
#   - TRUNCATE + COPY quand la structure ne change pas (les vues qui lisent
#     la table restent valides) ; DROP + CREATE seulement si la structure
#     change côté KORA (l'erreur est loggée si une vue en dépend) ;
#   - une transaction par table : en cas d'échec, la table garde ses données
#     de la veille.
#
# DIFFÉRENCES AVEC GREENO :
#   - les types d'origine sont conservés (date, timestamp, numeric, integer,
#     boolean, json…) ; seuls les types propres à harmdb (enum, domaine)
#     et les tableaux deviennent TEXT ;
#   - transfert par COPY (plus rapide que des INSERT) ;
#   - les colonnes sensibles (mots de passe, jetons, codes) ne sont jamais
#     copiées, et les tables techniques (sessions, jetons, migrations) sont
#     exclues.
#
# CONNEXION : harmdb est sur la même instance Cloud SQL que GREENO (seul le
#   nom de base change) ; le chargement tourne donc sur Railway, avec
#   greeno_tables_loader.py (adresse IP autorisée). Compte en lecture seule
#   fourni par l'IT. Variables :
#   KORA_DB_NAME, KORA_DB_USER, KORA_DB_PASSWORD ; KORA_DB_HOST et
#   KORA_DB_PORT (défaut : ceux de GREENO), KORA_DB_SSLMODE (défaut : require),
#   KORA_DB_SCHEMA (défaut : public),
#   KORA_EXCLUDE (facultatif : tables à exclure en plus, séparées par des
#   virgules).
#
# LOGGING : une ligne par table dans bronze_meta.run_log, source = "kora".
#
# USAGE : python bronze/kora/kora_tables_loader.py            (toutes les tables)
#         python bronze/kora/kora_tables_loader.py contrat client   (certaines)

import io
import os
import re
import sys
import time
import logging

import psycopg2
from dotenv import load_dotenv

sys.path.append(os.path.join(os.path.dirname(__file__), '..', '..'))
from database.db_client import get_db_connection, init_schemas, init_run_log, log_run

logging.basicConfig(level=logging.INFO, format="%(asctime)s - %(levelname)s - %(message)s")
logger = logging.getLogger(__name__)
load_dotenv()

SOURCE = "kora"
PREFIX = "kora_"

# Tables techniques jamais copiées
EXCLUDE = {
    'migrations', 'schema_migrations', 'sessions', 'password_resets',
    'password_reset_tokens', 'personal_access_tokens', 'failed_jobs', 'jobs',
    'job_batches', 'cache', 'cache_locks', 'oauth_access_tokens',
    'oauth_refresh_tokens', 'oauth_auth_codes', 'oauth_clients',
    'oauth_personal_access_clients', 'spatial_ref_sys',
}
EXCLUDE |= {t.strip() for t in (os.getenv("KORA_EXCLUDE") or "").split(",") if t.strip()}

# Colonnes sensibles jamais copiées (nom contenant l'un de ces motifs)
SENSITIVE = re.compile(
    r"(pass(word|wd)?|pwd|mot_?de_?passe|mdp|token|secret|api_?key|otp|"
    r"remember|salt|hash|pin_code|code_pin)", re.IGNORECASE)

# Types copiés tels quels ; tout le reste (enum, domaine, tableau…) → TEXT
KEEP_TYPES = re.compile(
    r"^(smallint|integer|bigint|numeric(\(\d+,\d+\))?|real|double precision|"
    r"boolean|date|time( without time zone)?|timestamp( with(out)? time zone)?|"
    r"interval|text|character varying(\(\d+\))?|character(\(\d+\))?|"
    r"json|jsonb|uuid)$")

SCHEMA = os.getenv("KORA_DB_SCHEMA") or "public"


def get_kora_conn():
    host = os.getenv("KORA_DB_HOST") or os.getenv("GREENO_DB_HOST")
    port = os.getenv("KORA_DB_PORT") or os.getenv("GREENO_DB_PORT") or 5432
    missing = [v for v in ("KORA_DB_NAME", "KORA_DB_USER", "KORA_DB_PASSWORD") if not os.getenv(v)]
    if not host:
        missing.append("KORA_DB_HOST (ou GREENO_DB_HOST)")
    if missing:
        raise ValueError(f"Variables manquantes : {missing}")
    conn = psycopg2.connect(
        host=host,
        port=int(port),
        dbname=os.getenv("KORA_DB_NAME"),
        user=os.getenv("KORA_DB_USER"),
        password=os.getenv("KORA_DB_PASSWORD"),
        sslmode=os.getenv("KORA_DB_SSLMODE") or "require",
        connect_timeout=30,
        application_name="delta_kora_loader",
    )
    # Lecture seule et cohérente : toutes les tables vues au même instant
    conn.set_session(readonly=True, isolation_level="REPEATABLE READ")
    return conn


def get_tables(src_cur, only=None):
    src_cur.execute("""
        SELECT c.relname
        FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = %s AND c.relkind IN ('r', 'p')
          AND has_table_privilege(c.oid, 'SELECT')
        ORDER BY c.relname
    """, (SCHEMA,))
    names = [r[0] for r in src_cur.fetchall()]
    skipped = [t for t in names if t in EXCLUDE]
    if skipped:
        logger.info(f"Tables exclues : {', '.join(skipped)}")
    names = [t for t in names if t not in EXCLUDE]
    if only:
        names = [t for t in names if t in only]
    return names


def get_columns(src_cur, table):
    """(nom, type cible, expression SELECT) des colonnes copiées, dans l'ordre."""
    src_cur.execute("""
        SELECT a.attname, format_type(a.atttypid, a.atttypmod)
        FROM pg_attribute a
        JOIN pg_class c ON c.oid = a.attrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = %s AND c.relname = %s
          AND a.attnum > 0 AND NOT a.attisdropped
          AND has_column_privilege(c.oid, a.attnum, 'SELECT')
        ORDER BY a.attnum
    """, (SCHEMA, table))
    cols, masked = [], []
    for name, typ in src_cur.fetchall():
        if SENSITIVE.search(name):
            masked.append(name)
            continue
        if KEEP_TYPES.match(typ):
            cols.append((name, typ, f'"{name}"'))
        else:
            cols.append((name, "text", f'"{name}"::text'))
    if masked:
        logger.info(f"{table} : colonnes sensibles non copiées : {', '.join(masked)}")
    return cols


def dest_structure(dst_cur, silver_table):
    dst_cur.execute("""
        SELECT a.attname, format_type(a.atttypid, a.atttypmod)
        FROM pg_attribute a
        JOIN pg_class c ON c.oid = a.attrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = 'silver' AND c.relname = %s
          AND a.attnum > 0 AND NOT a.attisdropped AND a.attname <> 'loaded_at'
        ORDER BY a.attnum
    """, (silver_table,))
    return [tuple(r) for r in dst_cur.fetchall()]


def sync_table(src_conn, dst_conn, dst_log, table):
    start = time.time()
    silver_table = PREFIX + table
    try:
        src_cur = src_conn.cursor()
        cols = get_columns(src_cur, table)
        if not cols:
            logger.warning(f"{table} : aucune colonne lisible, ignorée")
            src_cur.close()
            return 0

        # Lecture : COPY de la table source vers un tampon mémoire (CSV)
        buf = io.StringIO()
        select = ", ".join(expr for _, _, expr in cols)
        src_cur.copy_expert(
            f'COPY (SELECT {select} FROM "{SCHEMA}"."{table}") TO STDOUT WITH (FORMAT csv)', buf)
        src_cur.close()
        buf.seek(0)

        dst_cur = dst_conn.cursor()
        dst_cur.execute("SET LOCAL lock_timeout = '60s'")
        dst_cur.execute("SET LOCAL statement_timeout = '15min'")
        wanted = [(n, t) for n, t, _ in cols]
        if dest_structure(dst_cur, silver_table) == wanted:
            # Même structure : on vide et on recharge sans supprimer la table
            dst_cur.execute(f'TRUNCATE silver."{silver_table}"')
        else:
            col_defs = ", ".join(f'"{n}" {t}' for n, t in wanted)
            dst_cur.execute(f'DROP TABLE IF EXISTS silver."{silver_table}"')
            dst_cur.execute(f'CREATE TABLE silver."{silver_table}" ({col_defs}, '
                            f'loaded_at TIMESTAMPTZ NOT NULL DEFAULT NOW())')
            logger.info(f"{table} : table silver.{silver_table} (re)créée")

        col_list = ", ".join(f'"{n}"' for n, _ in wanted)
        dst_cur.copy_expert(
            f'COPY silver."{silver_table}" ({col_list}) FROM STDIN WITH (FORMAT csv)', buf)
        dst_cur.execute(f'SELECT count(*) FROM silver."{silver_table}"')
        count = dst_cur.fetchone()[0]
        dst_conn.commit()
        dst_cur.close()

        log_run(conn=dst_log, source=SOURCE, entity=table, status="success",
                rows_count=count, minio_prefix=None, duration_sec=time.time() - start)
        logger.info(f"✅ {table} → silver.{silver_table} : {count:,} lignes ({time.time() - start:.1f}s)")
        return count

    except Exception as e:
        dst_conn.rollback()
        log_run(conn=dst_log, source=SOURCE, entity=table, status="error",
                rows_count=0, error_message=str(e)[:2000], duration_sec=time.time() - start)
        logger.error(f"❌ {table} : {e}")
        return None


def main(only=None):
    logger.info("=" * 50)
    logger.info("KORA (harmdb) — copie des tables vers Silver")
    logger.info("=" * 50)

    src_conn = get_kora_conn()
    dst_conn = get_db_connection()
    dst_log = get_db_connection()
    init_schemas(dst_log)
    init_run_log(dst_log)

    src_cur = src_conn.cursor()
    tables = get_tables(src_cur, only)
    src_cur.close()
    logger.info(f"Tables à copier : {len(tables)}")

    total, errors = 0, []
    for table in tables:
        n = sync_table(src_conn, dst_conn, dst_log, table)
        if n is None:
            errors.append(table)
        else:
            total += n

    src_conn.close()
    dst_conn.close()
    dst_log.close()

    logger.info("=" * 50)
    logger.info(f"TERMINÉ — {len(tables) - len(errors)}/{len(tables)} tables, {total:,} lignes")
    if errors:
        logger.error(f"Tables en échec : {', '.join(errors)}")
    logger.info("=" * 50)
    # Échec seulement si rien n'a pu être copié. On lève une exception plutôt
    # que sys.exit : une tâche Airflow la verra comme un échec normal.
    if tables and len(errors) == len(tables):
        raise RuntimeError("KORA : aucune table copiée")
    return {"tables": len(tables), "echecs": errors, "lignes": total}


if __name__ == "__main__":
    try:
        main(set(sys.argv[1:]) or None)
    except Exception as e:
        logger.error(str(e))
        sys.exit(1)
