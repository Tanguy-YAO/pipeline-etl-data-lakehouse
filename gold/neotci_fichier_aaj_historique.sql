-- ============================================================================
-- neotci_fichier_aaj_historique.sql  (22/12/2026, v5)
--
-- Archive du fichier quotidien envoyé à l'AAJ.
--
-- POURQUOI
--   recouvrement.neotci_fichier_quotidien est une vue : elle ne sait dire
--   que l'état d'aujourd'hui. Impossible de répondre à « que vous avons-nous
--   envoyé le 15 novembre ». Or c'est exactement la question qui se posera
--   le jour où le taux de performance sera discuté.
--
--   Cette table garde chaque photo telle qu'elle est partie. Pas une
--   reconstitution, une copie.
--
-- CE QU'ELLE NE COUVRE PAS
--   L'archive commence le jour où ce script est exécuté. Pour les jours
--   antérieurs, gold.unified_daily_snapshot permet une reconstitution
--   approchée depuis le 1er octobre 2026, mais approchée seulement : au
--   21/12 elle donne 12 076 clients en retard contre 11 977 dans le
--   fichier réel, parce que le périmètre de recouvrement.contrats_neotci
--   est plus strict que celui du snapshot. Une reconstitution dit l'état
--   du portefeuille à une date, pas ce qui a été envoyé. Les deux ne se
--   confondent pas et le second seul a valeur de preuve.
--
-- VOLUME
--   Environ 12 000 lignes par jour, soit 4,4 millions sur un an. À revoir
--   au bout de deux ans : une purge au-delà de 24 mois suffira largement,
--   la prescription contractuelle étant plus courte.
--
-- ORCHESTRATION
--   La fonction archiver_fichier_aaj() est appelée par le pipeline
--   quotidien, juste après le rafraîchissement de recouvrement.contrats
--   dont le fichier dépend. Elle est idempotente : relancée le même jour
--   elle ne duplique rien et le dit.
--
-- Exécution : tout le fichier d'un bloc, un seul onglet pgAdmin.
-- ============================================================================

SET lock_timeout = '60s';


-- ----------------------------------------------------------------------------
-- 0. Migration de la table d'archive
--
--    Deux changements depuis la première version : les colonnes sont
--    groupées par usage plutôt que dans l'ordre de l'article 4.1, et les
--    montants de dette sont renommés (montant_impayes_echu,
--    montant_non_echu, solde_total_contrat). CREATE TABLE IF NOT EXISTS
--    ne fait ni l'un ni l'autre, il faut donc reconstruire la table.
--    Les photos déjà archivées sont recopiées, aucune n'est perdue, et
--    le montant non échu est recalculé pour elles.
--
--    Ce bloc ne fait rien si la table est déjà à jour ou n'existe pas.
-- ----------------------------------------------------------------------------

DROP VIEW IF EXISTS recouvrement.v_neotci_fichier_derniere_photo;
DROP VIEW IF EXISTS recouvrement.v_neotci_fichier_journal;

DO $migration$
DECLARE
    v_a_jour BOOLEAN;
BEGIN
    SELECT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'recouvrement'
          AND table_name   = 'neotci_fichier_quotidien_hist'
          AND column_name  = 'montant_impayes_echu'
    ) INTO v_a_jour;

    IF NOT v_a_jour
       AND to_regclass('recouvrement.neotci_fichier_quotidien_hist') IS NOT NULL THEN
        ALTER TABLE recouvrement.neotci_fichier_quotidien_hist
            RENAME TO neotci_fichier_quotidien_hist_ancien;
        RAISE NOTICE 'Ancienne table mise de côté, ses photos vont être recopiées.';
    END IF;
END
$migration$;


-- ----------------------------------------------------------------------------
-- 1. La table d'archive
--    Mêmes colonnes que la vue, plus archive_le.
--    Clé : la photo du jour et le compte.
-- ----------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS recouvrement.neotci_fichier_quotidien_hist (
    date_photo                      DATE        NOT NULL,
    numero_compte                   TEXT        NOT NULL,
    numero_compteur                 TEXT,
    nom_client                      TEXT,
    telephone_1                     TEXT,
    telephone_2                     TEXT,
    region                          TEXT,
    localite                        TEXT,
    type_systeme                    TEXT,
    product_series                  TEXT,
    date_activation                 DATE,
    statut_contrat                  TEXT,
    jours_retard                    INTEGER,
    bucket_par                      TEXT,
    tranche_ordre                   INTEGER,
    montant_creance                 NUMERIC,
    acompte                         NUMERIC,
    mensualite                      NUMERIC,
    total_paye                      NUMERIC,
    pct_rembourse                   NUMERIC,
    montant_impayes_echu            NUMERIC,
    montant_non_echu                NUMERIC,
    solde_total_contrat             NUMERIC,
    date_dernier_paiement           DATE,
    jours_depuis_dernier_paiement   INTEGER,
    nb_paiements                    BIGINT,
    panne_non_resolue               TEXT,
    type_panne                      TEXT,
    date_declaration_panne          DATE,
    anciennete_panne_jours          INTEGER,
    nb_pannes_non_resolues          BIGINT,
    source_sav                      TEXT,
    code_agent_recouvrement         TEXT,
    agent_recouvrement              TEXT,
    archive_le                      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    PRIMARY KEY (date_photo, numero_compte)
);

CREATE INDEX IF NOT EXISTS idx_fichier_aaj_hist_date
    ON recouvrement.neotci_fichier_quotidien_hist (date_photo);
CREATE INDEX IF NOT EXISTS idx_fichier_aaj_hist_compte
    ON recouvrement.neotci_fichier_quotidien_hist (numero_compte, date_photo);

-- Recopie des photos archivées sous la v1, s'il y en a, puis suppression
-- de l'ancienne table.
DO $recopie$
BEGIN
    IF to_regclass('recouvrement.neotci_fichier_quotidien_hist_ancien') IS NOT NULL THEN
        INSERT INTO recouvrement.neotci_fichier_quotidien_hist (
            date_photo, numero_compte, numero_compteur, nom_client,
            telephone_1, telephone_2, region, localite,
            type_systeme, product_series, date_activation,
            statut_contrat, jours_retard, bucket_par, tranche_ordre,
            montant_creance, acompte, mensualite, total_paye, pct_rembourse,
            montant_impayes_echu, montant_non_echu, solde_total_contrat,
            date_dernier_paiement, jours_depuis_dernier_paiement, nb_paiements,
            panne_non_resolue, type_panne, date_declaration_panne,
            anciennete_panne_jours, nb_pannes_non_resolues, source_sav,
            code_agent_recouvrement, agent_recouvrement, archive_le
        )
        SELECT date_photo, numero_compte, numero_compteur, nom_client,
            telephone_1, telephone_2, region, localite,
            type_systeme, product_series, date_activation,
            statut_contrat, jours_retard, bucket_par, tranche_ordre,
            montant_creance, acompte, mensualite, total_paye, pct_rembourse,
            montant_impayes,
            GREATEST(montant_restant_du - montant_impayes, 0),
            montant_restant_du,
            date_dernier_paiement, jours_depuis_dernier_paiement, nb_paiements,
            panne_non_resolue, type_panne, date_declaration_panne,
            anciennete_panne_jours, nb_pannes_non_resolues, source_sav,
            code_agent_recouvrement, agent_recouvrement, archive_le
        FROM recouvrement.neotci_fichier_quotidien_hist_ancien
        ON CONFLICT (date_photo, numero_compte) DO NOTHING;

        DROP TABLE recouvrement.neotci_fichier_quotidien_hist_ancien;
        RAISE NOTICE 'Photos de la v1 recopiées, ancienne table supprimée.';
    END IF;
END
$recopie$;


COMMENT ON TABLE recouvrement.neotci_fichier_quotidien_hist IS
    'Archive du fichier quotidien AAJ, une photo par jour, telle qu''envoyée. Sert de preuve de ce qui a été transmis (contrat art. 2.3).';


-- ----------------------------------------------------------------------------
-- 2. La fonction d'archivage
--    Appelée une fois par jour par le pipeline. Ne duplique jamais une photo
--    déjà prise : si la journée est déjà archivée, elle le signale et sort.
-- ----------------------------------------------------------------------------

-- La fonction a d'abord existé sans argument. CREATE OR REPLACE ne remplace
-- pas une fonction dont la signature change : il en crée une seconde à côté,
-- et l'appel sans argument devient ambigu. On supprime donc l'ancienne.
DROP FUNCTION IF EXISTS recouvrement.archiver_fichier_aaj();

CREATE OR REPLACE FUNCTION recouvrement.archiver_fichier_aaj(
    p_remplacer BOOLEAN DEFAULT FALSE
)
RETURNS TEXT
LANGUAGE plpgsql
AS $$
DECLARE
    v_date     DATE;
    v_existant INTEGER;
    v_lignes   INTEGER;
BEGIN
    SELECT MAX(date_photo) INTO v_date
    FROM recouvrement.neotci_fichier_quotidien;

    IF v_date IS NULL THEN
        RETURN 'Rien à archiver : le fichier du jour est vide.';
    END IF;

    SELECT COUNT(*) INTO v_existant
    FROM recouvrement.neotci_fichier_quotidien_hist
    WHERE date_photo = v_date;

    IF v_existant > 0 AND NOT p_remplacer THEN
        RETURN format('Photo du %s déjà archivée (%s lignes), rien à faire. '
                      || 'Pour la refaire après une correction : '
                      || 'SELECT recouvrement.archiver_fichier_aaj(TRUE);',
                      v_date, v_existant);
    END IF;

    IF v_existant > 0 THEN
        DELETE FROM recouvrement.neotci_fichier_quotidien_hist
        WHERE date_photo = v_date;
        RAISE NOTICE 'Photo du % remplacée (% lignes supprimées).', v_date, v_existant;
    END IF;

    INSERT INTO recouvrement.neotci_fichier_quotidien_hist (
        date_photo, numero_compte, numero_compteur, nom_client,
        telephone_1, telephone_2, region, localite,
        type_systeme, product_series, date_activation,
        statut_contrat, jours_retard, bucket_par, tranche_ordre,
        montant_creance, acompte, mensualite, total_paye, pct_rembourse,
        montant_impayes_echu, montant_non_echu, solde_total_contrat,
        date_dernier_paiement, jours_depuis_dernier_paiement, nb_paiements,
        panne_non_resolue, type_panne, date_declaration_panne,
        anciennete_panne_jours, nb_pannes_non_resolues, source_sav,
        code_agent_recouvrement, agent_recouvrement
    )
    SELECT date_photo, numero_compte, numero_compteur, nom_client,
           telephone_1, telephone_2, region, localite,
           type_systeme, product_series, date_activation,
           statut_contrat, jours_retard, bucket_par, tranche_ordre,
           montant_creance, acompte, mensualite, total_paye, pct_rembourse,
           montant_impayes_echu, montant_non_echu, solde_total_contrat,
           date_dernier_paiement, jours_depuis_dernier_paiement, nb_paiements,
           panne_non_resolue, type_panne, date_declaration_panne,
           anciennete_panne_jours, nb_pannes_non_resolues, source_sav,
           code_agent_recouvrement, agent_recouvrement
    FROM recouvrement.neotci_fichier_quotidien;

    GET DIAGNOSTICS v_lignes = ROW_COUNT;

    RETURN format('Photo du %s archivée : %s lignes%s.', v_date, v_lignes,
                  CASE WHEN v_existant > 0 THEN ' (remplace la précédente)' ELSE '' END);
END;
$$;

COMMENT ON FUNCTION recouvrement.archiver_fichier_aaj(BOOLEAN) IS
    'Archive la photo du jour du fichier AAJ. Sans argument : ne touche pas à une journée déjà archivée. Avec TRUE : remplace la photo du jour, à n''utiliser qu''après correction d''une vue, jamais sur une photo déjà envoyée à l''AAJ.';


-- ----------------------------------------------------------------------------
-- 3. La dernière photo archivée
--    C'est elle que lit la question Metabase envoyée chaque matin. Lire
--    l'archive plutôt que la vue garantit que le mail et la trace disent
--    exactement la même chose.
--
--    Les colonnes sont nommées une par une et non reprises par *, pour que
--    archive_le, qui est une estampille interne, ne parte pas à l'AAJ.
-- ----------------------------------------------------------------------------

CREATE OR REPLACE VIEW recouvrement.v_neotci_fichier_derniere_photo AS
SELECT h.date_photo, h.numero_compte, h.numero_compteur, h.nom_client,
       h.telephone_1, h.telephone_2, h.region, h.localite,
       h.type_systeme, h.product_series, h.date_activation,
       h.statut_contrat, h.jours_retard, h.bucket_par, h.tranche_ordre,
       h.montant_creance, h.acompte, h.mensualite, h.total_paye, h.pct_rembourse,
       h.montant_impayes_echu, h.montant_non_echu, h.solde_total_contrat,
       h.date_dernier_paiement, h.jours_depuis_dernier_paiement, h.nb_paiements,
       h.panne_non_resolue, h.type_panne, h.date_declaration_panne,
       h.anciennete_panne_jours, h.nb_pannes_non_resolues, h.source_sav,
       h.code_agent_recouvrement, h.agent_recouvrement
FROM recouvrement.neotci_fichier_quotidien_hist h
WHERE h.date_photo = (SELECT MAX(date_photo)
                      FROM recouvrement.neotci_fichier_quotidien_hist);

COMMENT ON VIEW recouvrement.v_neotci_fichier_derniere_photo IS
    'Dernière photo archivée du fichier AAJ. Source de l''envoi quotidien : le mail et l''archive disent la même chose.';


-- ----------------------------------------------------------------------------
-- 4. Journal des envois
--    Une ligne par jour archivé. Sert à répondre en une requête à
--    « nous avez-vous envoyé la liste tous les jours de novembre ».
-- ----------------------------------------------------------------------------

CREATE OR REPLACE VIEW recouvrement.v_neotci_fichier_journal AS
SELECT date_photo,
       MIN(archive_le)                                        AS archive_le,
       COUNT(*)                                               AS lignes,
       COUNT(*) FILTER (WHERE tranche_ordre BETWEEN 1 AND 6)  AS portefeuille_vivant,
       COUNT(*) FILTER (WHERE tranche_ordre = 7)              AS stock_180j_et_plus,
       COUNT(*) FILTER (WHERE panne_non_resolue = 'Oui')      AS avec_panne_non_resolue,
       SUM(montant_impayes_echu)                              AS arriere_total
FROM recouvrement.neotci_fichier_quotidien_hist
GROUP BY date_photo
ORDER BY date_photo DESC;

COMMENT ON VIEW recouvrement.v_neotci_fichier_journal IS
    'Un jour par ligne : date de la photo, heure d''archivage, volumes et arriéré. Preuve de régularité des envois.';


-- ----------------------------------------------------------------------------
-- 5. Premier archivage, à faire tout de suite après la création
-- ----------------------------------------------------------------------------

SELECT recouvrement.archiver_fichier_aaj();


-- ============================================================================
-- CONTRÔLES
-- ============================================================================

-- 1. Le journal. Une ligne aujourd'hui, puis une de plus chaque matin.
SELECT * FROM recouvrement.v_neotci_fichier_journal;

-- 2. L'archive du jour doit être identique à la vue vivante.
--    Les trois nombres doivent être égaux et l'écart nul.
SELECT (SELECT COUNT(*) FROM recouvrement.neotci_fichier_quotidien)          AS vue_vivante,
       (SELECT COUNT(*) FROM recouvrement.v_neotci_fichier_derniere_photo)   AS derniere_photo,
       (SELECT COUNT(*) FROM recouvrement.neotci_fichier_quotidien_hist
         WHERE date_photo = CURRENT_DATE)                                    AS archive_du_jour,
       (SELECT COUNT(*) FROM (
            SELECT numero_compte FROM recouvrement.neotci_fichier_quotidien
            EXCEPT
            SELECT numero_compte FROM recouvrement.v_neotci_fichier_derniere_photo
        ) e)                                                                 AS comptes_manquants;

-- 3. Idempotence : relancer la fonction ne doit rien ajouter.
SELECT recouvrement.archiver_fichier_aaj();

-- 3 bis. Après une correction d'une vue en cours de journée, et seulement
--    dans ce cas, refaire la photo du jour :
-- SELECT recouvrement.archiver_fichier_aaj(TRUE);

-- 4. Suivi d'un client dans le temps, une fois plusieurs jours archivés.
--    Remplacer le numéro de compte.
-- SELECT date_photo, jours_retard, bucket_par, montant_impayes_echu, total_paye,
--        panne_non_resolue
-- FROM recouvrement.neotci_fichier_quotidien_hist
-- WHERE numero_compte = 'N686269'
-- ORDER BY date_photo;
