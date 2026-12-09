-- Loads the source files in synlet-data/ into the tables of ddl.sql.
--
-- Run order: ddl.sql, csv_parser.sql, then this script.
--
-- Prerequisite, once, as a DBA: a directory object that points to the
-- folder holding the source files on the database server, readable by the
-- schema owner. Example:
--   CREATE OR REPLACE DIRECTORY synlet_dir AS '/opt/oracle/synlet-data';
--   GRANT READ ON DIRECTORY synlet_dir TO <schema_owner>;
--
-- The script deletes all rows first, so it can be run again.
-- Load time is a few minutes; the Negative Genetic file has 569,139 rows.

SET SERVEROUTPUT ON SIZE UNLIMITED

-- TO_NUMBER must read '.' as the decimal point, whatever the client locale.
ALTER SESSION SET NLS_NUMERIC_CHARACTERS = '.,';

DELETE FROM essentiality_publication;
DELETE FROM essentiality;
DELETE FROM orthology;
DELETE FROM interaction_evidence;
DELETE FROM gene;
DELETE FROM publication;
DELETE FROM interaction_type;
DELETE FROM organism;
DELETE FROM dataset;

-- Initial data: one row per source file.
INSERT INTO dataset (provider, name, version, url, retrieved_on)
VALUES ('BioGRID', 'BIOGRID-SYSTEM-Synthetic_Lethality', '5.0.263',
        'https://downloads.thebiogrid.org/BioGRID/Release-Archive/BIOGRID-5.0.263/',
        DATE '2026-10-30');
INSERT INTO dataset (provider, name, version, url, retrieved_on)
VALUES ('BioGRID', 'BIOGRID-SYSTEM-Synthetic_Growth_Defect', '5.0.263',
        'https://downloads.thebiogrid.org/BioGRID/Release-Archive/BIOGRID-5.0.263/',
        DATE '2026-10-30');
INSERT INTO dataset (provider, name, version, url, retrieved_on)
VALUES ('BioGRID', 'BIOGRID-SYSTEM-Negative_Genetic', '5.0.263',
        'https://downloads.thebiogrid.org/BioGRID/Release-Archive/BIOGRID-5.0.263/',
        DATE '2026-10-30');
INSERT INTO dataset (provider, name, version, url, retrieved_on)
VALUES ('OMA', 'OMA-Pairs_HUMAN-YEAST', NULL,
        'https://omabrowser.org/oma/genomePW/',
        DATE '2026-12-02');
-- TODO: fill in provider and URL of the essentiality list.
INSERT INTO dataset (provider, name, version, url, retrieved_on)
VALUES ('Unknown', 'G-HumanEssential', NULL, NULL, DATE '2026-12-02');

-- Organisms that the OMA and essentiality files need. The BioGRID files
-- add the other organisms with the name BioGRID gives them.
INSERT INTO organism (taxon_id, scientific_name, common_name)
VALUES (9606, 'Homo sapiens', 'human');
INSERT INTO organism (taxon_id, scientific_name, common_name)
VALUES (559292, 'Saccharomyces cerevisiae (S288c)', 'baker''s yeast');

DECLARE
  c_directory   CONSTANT VARCHAR2(30)  := 'SYNLET_DIR';
  c_batch_size  CONSTANT PLS_INTEGER   := 10000;
  c_human       CONSTANT NUMBER        := 9606;
  c_yeast       CONSTANT NUMBER        := 559292;

  TYPE t_key_set       IS TABLE OF BOOLEAN                  INDEX BY VARCHAR2(40);
  TYPE t_key_to_id     IS TABLE OF NUMBER                   INDEX BY VARCHAR2(100);
  TYPE t_evidence_rows IS TABLE OF interaction_evidence%ROWTYPE INDEX BY PLS_INTEGER;

  -- Keys already in the database, so each row is inserted once.
  g_organisms          t_key_set;
  g_genes              t_key_set;
  g_publications       t_key_set;   -- TRUE once first_author is known
  g_interaction_types  t_key_to_id;

  -- BioGRID writes '-' for an empty value.
  FUNCTION dash_to_null (p_value IN VARCHAR2) RETURN VARCHAR2 IS
  BEGIN
    RETURN CASE WHEN p_value = '-' THEN NULL ELSE p_value END;
  END dash_to_null;

  FUNCTION dataset_id_of (p_name IN VARCHAR2) RETURN NUMBER IS
    l_id  dataset.dataset_id%TYPE;
  BEGIN
    SELECT dataset_id INTO l_id FROM dataset WHERE name = p_name;
    RETURN l_id;
  END dataset_id_of;

  PROCEDURE ensure_organism (p_taxon_id IN NUMBER, p_name IN VARCHAR2) IS
  BEGIN
    IF NOT g_organisms.EXISTS(TO_CHAR(p_taxon_id)) THEN
      INSERT INTO organism (taxon_id, scientific_name)
      VALUES (p_taxon_id, p_name);
      g_organisms(TO_CHAR(p_taxon_id)) := TRUE;
    END IF;
  END ensure_organism;

  -- Genes that only the OMA or essentiality file names have no symbol in
  -- any source; their Entrez ID stands in as the symbol.
  PROCEDURE ensure_gene (
    p_gene_id          IN NUMBER,
    p_taxon_id         IN NUMBER,
    p_symbol           IN VARCHAR2 DEFAULT NULL,
    p_systematic_name  IN VARCHAR2 DEFAULT NULL,
    p_biogrid_id       IN NUMBER   DEFAULT NULL
  ) IS
  BEGIN
    IF NOT g_genes.EXISTS(TO_CHAR(p_gene_id)) THEN
      INSERT INTO gene (gene_id, taxon_id, symbol, systematic_name, biogrid_id)
      VALUES (p_gene_id, p_taxon_id, NVL(p_symbol, TO_CHAR(p_gene_id)),
              p_systematic_name, p_biogrid_id);
      g_genes(TO_CHAR(p_gene_id)) := TRUE;
    END IF;
  END ensure_gene;

  -- p_author is BioGRID's 'Author' column, e.g. 'Goehring AS (2003)'.
  PROCEDURE ensure_publication (p_pmid IN NUMBER, p_author IN VARCHAR2 DEFAULT NULL) IS
    l_key     VARCHAR2(40) := TO_CHAR(p_pmid);
    l_author  publication.first_author%TYPE;
    l_year    publication.pub_year%TYPE;
  BEGIN
    IF p_author IS NOT NULL THEN
      l_author := TRIM(REGEXP_SUBSTR(p_author, '^(.*) \(\d{4}\)$', 1, 1, NULL, 1));
      l_year   := TO_NUMBER(REGEXP_SUBSTR(p_author, '\((\d{4})\)$', 1, 1, NULL, 1));
    END IF;

    IF NOT g_publications.EXISTS(l_key) THEN
      INSERT INTO publication (pmid, first_author, pub_year)
      VALUES (p_pmid, l_author, l_year);
      g_publications(l_key) := l_author IS NOT NULL;
    ELSIF NOT g_publications(l_key) AND l_author IS NOT NULL THEN
      -- First seen without an author (or only cited by the essentiality list).
      UPDATE publication
         SET first_author = l_author, pub_year = l_year
       WHERE pmid = p_pmid;
      g_publications(l_key) := TRUE;
    END IF;
  END ensure_publication;

  FUNCTION interaction_type_id_of (p_name IN VARCHAR2) RETURN NUMBER IS
    l_id  interaction_type.interaction_type_id%TYPE;
  BEGIN
    IF NOT g_interaction_types.EXISTS(p_name) THEN
      INSERT INTO interaction_type (name) VALUES (p_name)
      RETURNING interaction_type_id INTO l_id;
      g_interaction_types(p_name) := l_id;
    END IF;
    RETURN g_interaction_types(p_name);
  END interaction_type_id_of;

  PROCEDURE flush_evidence (p_rows IN OUT NOCOPY t_evidence_rows) IS
  BEGIN
    FORALL i IN 1 .. p_rows.COUNT
      INSERT INTO interaction_evidence VALUES p_rows(i);
    p_rows.DELETE;
  END flush_evidence;

  -- One BioGRID tab3 file: genes, organisms, publications, interactions.
  PROCEDURE load_biogrid (p_file_name IN VARCHAR2, p_dataset_name IN VARCHAR2) IS
    l_reader      csv_parser.t_reader;
    l_fields      csv_parser.t_fields;
    l_rows        t_evidence_rows;
    l_row         interaction_evidence%ROWTYPE;
    l_dataset_id  NUMBER := dataset_id_of(p_dataset_name);
    l_read        PLS_INTEGER := 0;
    l_loaded      PLS_INTEGER := 0;
    l_entrez_a    VARCHAR2(40);
    l_entrez_b    VARCHAR2(40);
    l_pmid        NUMBER;

    FUNCTION f (p_column IN VARCHAR2) RETURN VARCHAR2 IS
    BEGIN
      RETURN csv_parser.field(l_reader, l_fields, p_column);
    END f;
  BEGIN
    l_reader := csv_parser.open_file(c_directory, p_file_name, CHR(9), NULL);

    WHILE csv_parser.next_row(l_reader, l_fields) LOOP
      l_read     := l_read + 1;
      l_entrez_a := dash_to_null(f('Entrez Gene Interactor A'));
      l_entrez_b := dash_to_null(f('Entrez Gene Interactor B'));

      -- A few interactors have no Entrez Gene ID, the key of GENE.
      IF l_entrez_a IS NOT NULL AND l_entrez_b IS NOT NULL THEN
        ensure_organism(TO_NUMBER(f('Organism ID Interactor A')), f('Organism Name Interactor A'));
        ensure_organism(TO_NUMBER(f('Organism ID Interactor B')), f('Organism Name Interactor B'));

        ensure_gene(TO_NUMBER(l_entrez_a),
                    TO_NUMBER(f('Organism ID Interactor A')),
                    dash_to_null(f('Official Symbol Interactor A')),
                    dash_to_null(f('Systematic Name Interactor A')),
                    TO_NUMBER(dash_to_null(f('BioGRID ID Interactor A'))));
        ensure_gene(TO_NUMBER(l_entrez_b),
                    TO_NUMBER(f('Organism ID Interactor B')),
                    dash_to_null(f('Official Symbol Interactor B')),
                    dash_to_null(f('Systematic Name Interactor B')),
                    TO_NUMBER(dash_to_null(f('BioGRID ID Interactor B'))));

        -- 'PUBMED:12686605' -> 12686605
        l_pmid := TO_NUMBER(SUBSTR(f('Publication Source'), INSTR(f('Publication Source'), ':') + 1));
        ensure_publication(l_pmid, dash_to_null(f('Author')));

        l_row.biogrid_interaction_id := TO_NUMBER(f('BioGRID Interaction ID'));
        l_row.gene_a_id              := TO_NUMBER(l_entrez_a);
        l_row.gene_b_id              := TO_NUMBER(l_entrez_b);
        l_row.interaction_type_id    := interaction_type_id_of(f('Experimental System'));
        l_row.pmid                   := l_pmid;
        l_row.dataset_id             := l_dataset_id;
        l_row.throughput             := f('Throughput');
        l_row.score                  := TO_NUMBER(dash_to_null(f('Score')));
        l_row.qualifications         := dash_to_null(f('Qualifications'));
        l_row.source_db              := f('Source Database');

        l_rows(l_rows.COUNT + 1) := l_row;
        l_loaded := l_loaded + 1;
        IF l_rows.COUNT >= c_batch_size THEN
          flush_evidence(l_rows);
        END IF;
      END IF;
    END LOOP;

    flush_evidence(l_rows);
    csv_parser.close_file(l_reader);
    DBMS_OUTPUT.PUT_LINE(RPAD(p_file_name, 60) || ' read ' || l_read
      || ', loaded ' || l_loaded || ', skipped ' || (l_read - l_loaded));
  EXCEPTION
    WHEN OTHERS THEN
      csv_parser.close_file(l_reader);
      RAISE;
  END load_biogrid;

  -- OMA pairwise orthologs: human gene (EntrezGene_1) to model organism gene (EntrezGene_2).
  PROCEDURE load_oma (
    p_file_name        IN VARCHAR2,
    p_dataset_name     IN VARCHAR2,
    p_ortholog_taxon   IN NUMBER
  ) IS
    l_reader      csv_parser.t_reader;
    l_fields      csv_parser.t_fields;
    l_pairs       t_key_set;
    l_dataset_id  NUMBER := dataset_id_of(p_dataset_name);
    l_read        PLS_INTEGER := 0;
    l_loaded      PLS_INTEGER := 0;
    l_human       VARCHAR2(40);
    l_ortholog    VARCHAR2(40);
  BEGIN
    l_reader := csv_parser.open_file(c_directory, p_file_name, ',');

    WHILE csv_parser.next_row(l_reader, l_fields) LOOP
      l_read     := l_read + 1;
      l_human    := csv_parser.field(l_reader, l_fields, 'EntrezGene_1');
      l_ortholog := csv_parser.field(l_reader, l_fields, 'EntrezGene_2');

      -- Skip OMA entries without an Entrez ID and pairs listed twice.
      IF l_human IS NOT NULL AND l_ortholog IS NOT NULL
         AND NOT l_pairs.EXISTS(l_human || ':' || l_ortholog)
      THEN
        ensure_gene(TO_NUMBER(l_human), c_human);
        ensure_gene(TO_NUMBER(l_ortholog), p_ortholog_taxon);

        INSERT INTO orthology (human_gene_id, ortholog_gene_id, dataset_id)
        VALUES (TO_NUMBER(l_human), TO_NUMBER(l_ortholog), l_dataset_id);

        l_pairs(l_human || ':' || l_ortholog) := TRUE;
        l_loaded := l_loaded + 1;
      END IF;
    END LOOP;

    csv_parser.close_file(l_reader);
    DBMS_OUTPUT.PUT_LINE(RPAD(p_file_name, 60) || ' read ' || l_read
      || ', loaded ' || l_loaded || ', skipped ' || (l_read - l_loaded));
  EXCEPTION
    WHEN OTHERS THEN
      csv_parser.close_file(l_reader);
      RAISE;
  END load_oma;

  -- Human essentiality list: one classification per gene plus its PMIDs.
  PROCEDURE load_essentiality (p_file_name IN VARCHAR2, p_dataset_name IN VARCHAR2) IS
    l_reader      csv_parser.t_reader;
    l_fields      csv_parser.t_fields;
    l_sources     csv_parser.t_fields;
    l_pmids       t_key_set;
    l_dataset_id  NUMBER := dataset_id_of(p_dataset_name);
    l_read        PLS_INTEGER := 0;
    l_gene_id     NUMBER;
    l_essential   essentiality.is_essential%TYPE;
    l_pmid        VARCHAR2(40);
  BEGIN
    l_reader := csv_parser.open_file(c_directory, p_file_name, CHR(9), NULL);

    WHILE csv_parser.next_row(l_reader, l_fields) LOOP
      l_read    := l_read + 1;
      l_gene_id := TO_NUMBER(csv_parser.field(l_reader, l_fields, 'Gene ID'));
      ensure_gene(l_gene_id, c_human);

      -- csv_parser.field takes PL/SQL records, so it cannot be called inside SQL.
      l_essential := CASE csv_parser.field(l_reader, l_fields,
                                           'Essentiality (determined from multiple datasets)')
                       WHEN 'Essential' THEN 'Y'
                       ELSE 'N'
                     END;
      INSERT INTO essentiality (gene_id, is_essential, dataset_id)
      VALUES (l_gene_id, l_essential, l_dataset_id);

      -- 'PMID:26472758,PMID:26472760' -> one row per distinct PMID
      l_sources := csv_parser.split(
        csv_parser.field(l_reader, l_fields, 'Data Source'), ',', NULL);
      l_pmids.DELETE;
      FOR i IN 1 .. l_sources.COUNT LOOP
        l_pmid := TRIM(SUBSTR(l_sources(i), INSTR(l_sources(i), ':') + 1));
        IF l_pmid IS NOT NULL AND NOT l_pmids.EXISTS(l_pmid) THEN
          ensure_publication(TO_NUMBER(l_pmid));
          INSERT INTO essentiality_publication (gene_id, pmid)
          VALUES (l_gene_id, TO_NUMBER(l_pmid));
          l_pmids(l_pmid) := TRUE;
        END IF;
      END LOOP;
    END LOOP;

    csv_parser.close_file(l_reader);
    DBMS_OUTPUT.PUT_LINE(RPAD(p_file_name, 60) || ' read ' || l_read
      || ', loaded ' || l_read || ', skipped 0');
  EXCEPTION
    WHEN OTHERS THEN
      csv_parser.close_file(l_reader);
      RAISE;
  END load_essentiality;

BEGIN
  FOR r IN (SELECT taxon_id FROM organism) LOOP
    g_organisms(TO_CHAR(r.taxon_id)) := TRUE;
  END LOOP;

  -- BioGRID first: it is the only source with gene symbols.
  load_biogrid('BIOGRID-SYSTEM-Synthetic_Lethality-5.0.263.tab3.txt',
               'BIOGRID-SYSTEM-Synthetic_Lethality');
  load_biogrid('BIOGRID-SYSTEM-Synthetic_Growth_Defect-5.0.263.tab3.txt',
               'BIOGRID-SYSTEM-Synthetic_Growth_Defect');
  load_biogrid('BIOGRID-SYSTEM-Negative_Genetic-5.0.263.tab3.txt',
               'BIOGRID-SYSTEM-Negative_Genetic');
  load_oma('OMA-Pairs_HUMAN-YEAST_2026-12-02_071727.csv',
           'OMA-Pairs_HUMAN-YEAST', c_yeast);
  load_essentiality('G-HumanEssential.tsv', 'G-HumanEssential');
END;
/

COMMIT;

SELECT 'dataset' AS table_name, COUNT(*) AS row_count FROM dataset
UNION ALL SELECT 'organism', COUNT(*) FROM organism
UNION ALL SELECT 'interaction_type', COUNT(*) FROM interaction_type
UNION ALL SELECT 'publication', COUNT(*) FROM publication
UNION ALL SELECT 'gene', COUNT(*) FROM gene
UNION ALL SELECT 'interaction_evidence', COUNT(*) FROM interaction_evidence
UNION ALL SELECT 'orthology', COUNT(*) FROM orthology
UNION ALL SELECT 'essentiality', COUNT(*) FROM essentiality
UNION ALL SELECT 'essentiality_publication', COUNT(*) FROM essentiality_publication;
