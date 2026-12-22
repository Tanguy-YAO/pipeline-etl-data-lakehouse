# silver/surge/service_tasks_loader.py
#
# RÔLE : Charger l'export ZOLA des service tasks (dépannages, réclamations,
# mouvements de parc, relances) vers silver.surge_service_tasks.
#
# On charge TOUT l'export sans filtrer : la table silver est la preuve
# brute. Le tri entre vraies pannes et actions de recouvrement se fait
# plus loin, dans les vues gold (gold/surge_service_tasks_views.sql).
#
# SOURCE : Google Drive, surge_daily_logs/surge_tasks/, le CSV le plus
# récent dont le nom contient "task". Colonnes attendues (export ZOLA) :
#   id, customer_name, region, district, ward, retail_location_name,
#   installation_id, customer_id, financial_type, status, assignee,
#   action, old_did, new_did, notes, requested, assigned, completed
#
# JOINTURE : installation_id est la clé. Côté recouvrement,
#   numero_contrat = 'N' || installation_id  (vérifié sur 13 700 / 13 700
#   contrats NEoTCI le 21/12/2026).
#
# VOLUME : environ 500 000 lignes. Lecture et upsert par morceaux pour
# ne pas tout tenir en mémoire.
#
# LOGGING : une ligne dans bronze_meta.run_log, source = "surge",
# entity = "service_tasks".
#
# ORCHESTRATION : expose load_service_tasks() qui retourne le nombre de
# lignes chargées et lève une exception en cas d'échec, pour qu'un
# PythonOperator Airflow puisse l'appeler tel quel.

import os
import sys
import time
import logging

import pandas as pd
from psycopg2.extras import execute_values
from dotenv import load_dotenv

sys.path.append(os.path.join(os.path.dirname(__file__), '..', '..'))
from database.db_client import (
    get_db_connection, init_schemas, init_run_log, log_run
)
from bronze.surge.surge_extractor import (
    get_drive_service, find_folder_id, list_csv_files, download_csv
)

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s - %(levelname)s - %(message)s"
)
logger = logging.getLogger(__name__)


DRIVE_SUBFOLDER = "surge_tasks"
NAME_FILTER = "task"
CHUNK_ROWS = 50_000

COLUMNS = [
    "id", "customer_name", "region", "district", "ward",
    "retail_location_name", "installation_id", "customer_id",
    "financial_type", "status", "assignee", "action",
    "old_did", "new_did", "notes", "requested", "assigned", "completed",
]

DATE_COLUMNS = ["requested", "assigned", "completed"]

CREATE_TABLE_SQL = """
CREATE TABLE IF NOT EXISTS silver.surge_service_tasks (
    id                      BIGINT PRIMARY KEY,
    customer_name           TEXT,
    region                  TEXT,
    district                TEXT,
    ward                    TEXT,
    retail_location_name    TEXT,
    installation_id         TEXT,
    customer_id             TEXT,
    financial_type          TEXT,
    status                  TEXT,
    assignee                TEXT,
    action                  TEXT,
    old_did                 TEXT,
    new_did                 TEXT,
    notes                   TEXT,
    requested               DATE,
    assigned                DATE,
    completed               DATE,
    charge_le               TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_service_tasks_installation
    ON silver.surge_service_tasks(installation_id);
CREATE INDEX IF NOT EXISTS idx_service_tasks_statut_action
    ON silver.surge_service_tasks(status, action);
CREATE INDEX IF NOT EXISTS idx_service_tasks_requested
    ON silver.surge_service_tasks(requested);

COMMENT ON TABLE silver.surge_service_tasks IS
    'Export ZOLA des service tasks, chargé sans filtre. Le tri entre pannes et actions de recouvrement se fait dans les vues gold.';
"""

UPSERT_SQL = """
INSERT INTO silver.surge_service_tasks (
    id, customer_name, region, district, ward, retail_location_name,
    installation_id, customer_id, financial_type, status, assignee,
    action, old_did, new_did, notes, requested, assigned, completed,
    charge_le
) VALUES %s
ON CONFLICT (id) DO UPDATE SET
    customer_name        = EXCLUDED.customer_name,
    region               = EXCLUDED.region,
    district             = EXCLUDED.district,
    ward                 = EXCLUDED.ward,
    retail_location_name = EXCLUDED.retail_location_name,
    installation_id      = EXCLUDED.installation_id,
    customer_id          = EXCLUDED.customer_id,
    financial_type       = EXCLUDED.financial_type,
    status               = EXCLUDED.status,
    assignee             = EXCLUDED.assignee,
    action               = EXCLUDED.action,
    old_did              = EXCLUDED.old_did,
    new_did              = EXCLUDED.new_did,
    notes                = EXCLUDED.notes,
    requested            = EXCLUDED.requested,
    assigned             = EXCLUDED.assigned,
    completed            = EXCLUDED.completed,
    charge_le            = EXCLUDED.charge_le;
"""


def _nettoyer(valeur):
    """Chaîne vide, 'nan' et 'None' deviennent NULL."""
    if valeur is None:
        return None
    texte = str(valeur).strip()
    if texte == "" or texte.lower() in ("nan", "none", "null"):
        return None
    return texte


def _date(valeur):
    """Date ISO ou NULL. L'export ZOLA écrit AAAA-MM-JJ."""
    texte = _nettoyer(valeur)
    if texte is None:
        return None
    try:
        return pd.to_datetime(texte, errors="raise").date()
    except Exception:
        return None


def _trouver_fichier(service):
    """
    Le CSV le plus récent du dossier surge_tasks dont le nom contient 'task'.

    Chaque fichier déposé est un export complet de l'historique, pas un
    morceau : seul le plus récent est chargé, les précédents restent dans
    le dossier comme archive.
    """
    racine = os.getenv("SURGE_DRIVE_FOLDER", "surge_daily_logs")
    racine_id = find_folder_id(service, racine)
    if not racine_id:
        raise ValueError(f"Dossier Drive '{racine}' introuvable")

    dossier_id = find_folder_id(service, DRIVE_SUBFOLDER, racine_id)
    if not dossier_id:
        raise ValueError(f"Dossier '{DRIVE_SUBFOLDER}' introuvable dans {racine}")

    fichiers = list_csv_files(service, dossier_id)
    retenus = [f for f in fichiers if NAME_FILTER in f["name"].lower()]
    if not retenus:
        raise ValueError(f"Aucun CSV contenant '{NAME_FILTER}' dans {DRIVE_SUBFOLDER}")

    # list_csv_files trie déjà par modifiedTime décroissant
    logger.info(f"{len(retenus)} export(s) dans le dossier, le plus récent retenu")
    return retenus[0]


def _preparer(df):
    """Renvoie la liste des tuples prêts pour l'upsert, lignes sans id exclues."""
    manquantes = [c for c in COLUMNS if c not in df.columns]
    if manquantes:
        raise ValueError(f"Colonnes absentes de l'export : {manquantes}")

    df = df[COLUMNS].copy()
    for colonne in COLUMNS:
        if colonne in DATE_COLUMNS:
            df[colonne] = df[colonne].map(_date)
        else:
            df[colonne] = df[colonne].map(_nettoyer)

    df = df[df["id"].notna()]
    df = df.drop_duplicates(subset=["id"], keep="last")

    maintenant = pd.Timestamp.now(tz="UTC")
    lignes = []
    for ligne in df.itertuples(index=False, name=None):
        try:
            identifiant = int(ligne[0])
        except (TypeError, ValueError):
            continue
        lignes.append((identifiant,) + ligne[1:] + (maintenant,))
    return lignes


def load_service_tasks(chemin_local=None):
    """
    Charge l'export dans silver.surge_service_tasks.

    chemin_local : chemin d'un CSV déjà sur le disque. Sans lui, le
    fichier est pris sur Google Drive, ce qui suppose une vraie clé de
    service dans GOOGLE_CREDENTIALS_PATH. En local ce fichier ne contient
    que le marqueur remplacé par GitHub Actions, d'où l'option.
    """
    load_dotenv()
    debut = time.time()

    logger.info("=" * 50)
    logger.info("SILVER LOADER — SURGE SERVICE TASKS")
    logger.info("=" * 50)

    service = None if chemin_local else get_drive_service()
    conn = get_db_connection()

    init_schemas(conn)
    init_run_log(conn)

    cur = conn.cursor()
    cur.execute(CREATE_TABLE_SQL)
    conn.commit()
    cur.close()
    logger.info("Table silver.surge_service_tasks prête")

    if chemin_local:
        if not os.path.exists(chemin_local):
            raise FileNotFoundError(f"Fichier introuvable : {chemin_local}")
        logger.info(f"Fichier local : {chemin_local}")
    else:
        fichier = _trouver_fichier(service)
        logger.info(f"Fichier Drive retenu : {fichier['name']}")

    chemin = chemin_local
    telecharge = False
    total = 0
    try:
        if not chemin_local:
            chemin = download_csv(service, fichier["id"], DRIVE_SUBFOLDER)
            telecharge = True

        lecteur = pd.read_csv(
            chemin, dtype=str, chunksize=CHUNK_ROWS,
            keep_default_na=False, na_values=[""]
        )
        for numero, morceau in enumerate(lecteur, start=1):
            lignes = _preparer(morceau)
            if not lignes:
                continue
            cur = conn.cursor()
            execute_values(cur, UPSERT_SQL, lignes, page_size=2000)
            conn.commit()
            cur.close()
            total += len(lignes)
            logger.info(f"  morceau {numero} : {len(lignes):,} lignes (cumul {total:,})")

        duree = time.time() - debut
        log_run(conn, "surge", "service_tasks", "success",
                rows_count=total, duration_sec=duree)

    except Exception as erreur:
        conn.rollback()
        log_run(conn, "surge", "service_tasks", "error",
                rows_count=total, error_message=str(erreur),
                duration_sec=time.time() - debut)
        conn.close()
        logger.error(f"Erreur : {erreur}", exc_info=True)
        raise

    finally:
        # On ne supprime que le temporaire téléchargé, jamais le fichier
        # que l'utilisateur a désigné sur son disque.
        if telecharge and chemin and os.path.exists(chemin):
            os.unlink(chemin)

    # Contrôles
    cur = conn.cursor()
    cur.execute("SELECT COUNT(*), MIN(requested), MAX(requested) FROM silver.surge_service_tasks")
    nb, plus_ancien, plus_recent = cur.fetchone()
    cur.execute("""
        SELECT COUNT(*)
        FROM silver.surge_service_tasks t
        WHERE EXISTS (
            SELECT 1 FROM silver.surge_contracts c
            WHERE c.installation_id = t.installation_id
        )
    """)
    rattachees = cur.fetchone()[0]
    cur.close()
    conn.close()

    duree = time.time() - debut
    logger.info("=" * 50)
    logger.info("SERVICE TASKS TERMINÉ")
    logger.info(f"   Lignes chargées    : {total:,}")
    logger.info(f"   Table              : {nb:,} lignes")
    logger.info(f"   Période            : {plus_ancien} → {plus_recent}")
    logger.info(f"   Rattachées à un contrat : {rattachees:,} / {nb:,}")
    logger.info(f"   Durée              : {duree:.1f}s")
    logger.info("=" * 50)

    return total


if __name__ == "__main__":
    # Depuis Google Drive (GitHub Actions, Railway) :
    #     python silver/surge/service_tasks_loader.py
    # Depuis un CSV déjà téléchargé (poste local, sans clé de service) :
    #     python silver/surge/service_tasks_loader.py "C:\\chemin\\service_tasks_4.csv"
    load_service_tasks(sys.argv[1] if len(sys.argv) > 1 else None)
