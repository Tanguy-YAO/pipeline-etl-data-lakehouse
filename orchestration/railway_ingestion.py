# =============================================================================
# ORCHESTRATION DE L'INGESTION SUR RAILWAY (transitoire, en attendant Airflow)
# =============================================================================
#
# Railway est la seule machine dont l'adresse IP est autorisée sur l'instance
# Cloud SQL qui héberge greenodb et harmdb. Ce fichier est le SEUL endroit qui
# connaît l'ordre des étapes ; les chargeurs, eux, ne s'appellent jamais entre
# eux et exposent chacun une fonction main() autonome.
#
# Étapes et future traduction en DAG Airflow (une tâche par étape) :
#
#   greeno  : bronze/greeno/greeno_tables_loader.main()   -> PythonOperator
#   kora    : bronze/kora/kora_tables_loader.main()       -> PythonOperator
#   github  : declencher_pipeline_github()                -> disparaît : le
#             pipeline quotidien devient la suite du même DAG
#
#   greeno >> kora >> (transformations silver/gold)
#
# Règles à garder pour que la migration reste un simple branchement :
#   - chaque main() fait une seule chose, est relançable (TRUNCATE/DROP puis
#     copie complète) et lève une exception en cas d'échec, sans sys.exit ;
#   - la configuration passe uniquement par les variables d'environnement ;
#   - l'enchaînement et la tolérance aux échecs sont décidés ici, pas dans les
#     chargeurs.
#
# Lancement : python -m orchestration.railway_ingestion  (depuis la racine)
#             ou python bronze/greeno/greeno_tables_loader.py (commande
#             Railway actuelle, qui renvoie ici).
# =============================================================================

import json
import logging
import os
import sys
import urllib.request

sys.path.append(os.path.join(os.path.dirname(__file__), '..'))
sys.path.append(os.path.join(os.path.dirname(__file__), '..', 'bronze', 'greeno'))
sys.path.append(os.path.join(os.path.dirname(__file__), '..', 'bronze', 'kora'))

logging.basicConfig(level=logging.INFO, format="%(asctime)s [%(levelname)s] %(message)s")
logger = logging.getLogger("railway_ingestion")


def etape_greeno():
    import greeno_tables_loader
    return greeno_tables_loader.main()


def etape_kora():
    """harmdb : même instance que GREENO. Sans KORA_DB_NAME, étape sautée."""
    if not os.getenv("KORA_DB_NAME"):
        logger.warning("KORA_DB_NAME absent : étape KORA sautée")
        return None
    import kora_tables_loader
    return kora_tables_loader.main()


def declencher_pipeline_github():
    """Lance le pipeline GitHub Actions (UPYA, SURGE, gold) après l'ingestion.

    Les déclenchements planifiés de GitHub partent parfois avec plusieurs heures
    de retard ; Railway lance donc lui-même la suite. Variable Railway requise :
    GITHUB_PIPELINE_TOKEN (jeton fin, dépôt pipeline-etl-data-lakehouse,
    permission Actions : lecture et écriture). Sans jeton, rien n'est lancé.
    """
    token = os.getenv("GITHUB_PIPELINE_TOKEN")
    if not token:
        logger.warning("GITHUB_PIPELINE_TOKEN absent : pipeline GitHub non déclenché")
        return
    url = ("https://api.github.com/repos/Tanguy-YAO/pipeline-etl-data-lakehouse"
           "/actions/workflows/daily_pipeline.yml/dispatches")
    req = urllib.request.Request(
        url,
        data=json.dumps({"ref": "master"}).encode(),
        method="POST",
        headers={
            "Authorization": f"Bearer {token}",
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            logger.info(f"Pipeline GitHub déclenché (HTTP {r.status})")
    except Exception as e:
        logger.error(f"Échec du déclenchement du pipeline GitHub : {e}")


def run():
    # GREENO est bloquant comme avant : s'il échoue, l'exception remonte et le
    # job Railway est en échec. KORA est toléré : son échec est journalisé et
    # le pipeline GitHub est lancé quand même.
    etape_greeno()
    try:
        etape_kora()
    except Exception as e:
        logger.error(f"Étape KORA en échec : {e}")
    declencher_pipeline_github()


if __name__ == "__main__":
    run()
