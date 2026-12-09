-- Generic delimited-file reader (CSV, TSV) built on UTL_FILE.
--
-- The first line of a file is its header. Columns are looked up by their
-- header name, so loaders do not depend on column positions.
-- Files are assumed to be well-formed: no validation beyond what the
-- loader needs is done here.

CREATE OR REPLACE PACKAGE csv_parser AS
  TYPE t_fields  IS TABLE OF VARCHAR2(4000) INDEX BY PLS_INTEGER;
  TYPE t_columns IS TABLE OF PLS_INTEGER    INDEX BY VARCHAR2(200);

  TYPE t_reader IS RECORD (
    file_name  VARCHAR2(400),
    handle     UTL_FILE.FILE_TYPE,
    separator  VARCHAR2(1),
    quote      VARCHAR2(1),
    header     t_columns
  );

  -- Splits one line into fields. p_quote NULL turns quote handling off,
  -- which is right for TSV files whose text may contain quote characters.
  FUNCTION split (
    p_line       IN VARCHAR2,
    p_separator  IN VARCHAR2,
    p_quote      IN VARCHAR2 DEFAULT '"'
  ) RETURN t_fields;

  -- Opens a file in an Oracle directory object and reads its header line.
  -- A leading '#' on the header (BioGRID writes one) is dropped.
  FUNCTION open_file (
    p_directory  IN VARCHAR2,
    p_file_name  IN VARCHAR2,
    p_separator  IN VARCHAR2,
    p_quote      IN VARCHAR2 DEFAULT '"'
  ) RETURN t_reader;

  -- Reads the next non-empty data line. Returns FALSE at end of file.
  FUNCTION next_row (
    p_reader  IN OUT NOCOPY t_reader,
    p_fields  OUT NOCOPY t_fields
  ) RETURN BOOLEAN;

  -- Position of a header column. Raises an error if the header lacks it.
  FUNCTION column_index (
    p_reader  IN t_reader,
    p_column  IN VARCHAR2
  ) RETURN PLS_INTEGER;

  -- Value of a column in the current row, by header name.
  FUNCTION field (
    p_reader  IN t_reader,
    p_fields  IN t_fields,
    p_column  IN VARCHAR2
  ) RETURN VARCHAR2;

  PROCEDURE close_file (p_reader IN OUT NOCOPY t_reader);
END csv_parser;
/

CREATE OR REPLACE PACKAGE BODY csv_parser AS
  c_max_line CONSTANT PLS_INTEGER := 32767;

  FUNCTION strip_line_end (p_line IN VARCHAR2) RETURN VARCHAR2 IS
  BEGIN
    -- Files written on Windows end lines with CR LF; UTL_FILE removes only LF.
    RETURN RTRIM(p_line, CHR(13));
  END strip_line_end;

  FUNCTION split_plain (
    p_line       IN VARCHAR2,
    p_separator  IN VARCHAR2
  ) RETURN t_fields IS
    l_fields  t_fields;
    l_start   PLS_INTEGER := 1;
    l_pos     PLS_INTEGER;
    l_count   PLS_INTEGER := 0;
  BEGIN
    LOOP
      l_pos   := INSTR(p_line, p_separator, l_start);
      l_count := l_count + 1;
      IF l_pos = 0 THEN
        l_fields(l_count) := SUBSTR(p_line, l_start);
        EXIT;
      END IF;
      l_fields(l_count) := SUBSTR(p_line, l_start, l_pos - l_start);
      l_start := l_pos + 1;
    END LOOP;
    RETURN l_fields;
  END split_plain;

  FUNCTION split_quoted (
    p_line       IN VARCHAR2,
    p_separator  IN VARCHAR2,
    p_quote      IN VARCHAR2
  ) RETURN t_fields IS
    l_fields     t_fields;
    l_value      VARCHAR2(32767);
    l_char       VARCHAR2(1 CHAR);
    l_in_quotes  BOOLEAN := FALSE;
    l_count      PLS_INTEGER := 0;
    l_i          PLS_INTEGER := 1;
    l_len        PLS_INTEGER := NVL(LENGTH(p_line), 0);
  BEGIN
    WHILE l_i <= l_len LOOP
      l_char := SUBSTR(p_line, l_i, 1);
      IF l_in_quotes THEN
        IF l_char = p_quote THEN
          IF SUBSTR(p_line, l_i + 1, 1) = p_quote THEN
            -- Doubled quote inside a quoted field is one literal quote.
            l_value := l_value || p_quote;
            l_i := l_i + 1;
          ELSE
            l_in_quotes := FALSE;
          END IF;
        ELSE
          l_value := l_value || l_char;
        END IF;
      ELSIF l_char = p_quote THEN
        l_in_quotes := TRUE;
      ELSIF l_char = p_separator THEN
        l_count := l_count + 1;
        l_fields(l_count) := l_value;
        l_value := NULL;
      ELSE
        l_value := l_value || l_char;
      END IF;
      l_i := l_i + 1;
    END LOOP;
    l_count := l_count + 1;
    l_fields(l_count) := l_value;
    RETURN l_fields;
  END split_quoted;

  FUNCTION split (
    p_line       IN VARCHAR2,
    p_separator  IN VARCHAR2,
    p_quote      IN VARCHAR2 DEFAULT '"'
  ) RETURN t_fields IS
  BEGIN
    -- The character loop is only needed when the line holds a quote.
    IF p_quote IS NULL OR INSTR(p_line, p_quote) = 0 THEN
      RETURN split_plain(p_line, p_separator);
    END IF;
    RETURN split_quoted(p_line, p_separator, p_quote);
  END split;

  FUNCTION open_file (
    p_directory  IN VARCHAR2,
    p_file_name  IN VARCHAR2,
    p_separator  IN VARCHAR2,
    p_quote      IN VARCHAR2 DEFAULT '"'
  ) RETURN t_reader IS
    l_reader  t_reader;
    l_line    VARCHAR2(32767);
    l_header  t_fields;
    l_name    VARCHAR2(4000);
  BEGIN
    l_reader.file_name := p_file_name;
    l_reader.separator := p_separator;
    l_reader.quote     := p_quote;
    l_reader.handle    := UTL_FILE.FOPEN(p_directory, p_file_name, 'r', c_max_line);

    UTL_FILE.GET_LINE(l_reader.handle, l_line);
    l_line   := LTRIM(strip_line_end(l_line), '#');
    l_header := split(l_line, p_separator, p_quote);

    FOR i IN 1 .. l_header.COUNT LOOP
      l_name := TRIM(l_header(i));
      IF l_name IS NOT NULL THEN
        l_reader.header(l_name) := i;
      END IF;
    END LOOP;

    RETURN l_reader;
  END open_file;

  FUNCTION next_row (
    p_reader  IN OUT NOCOPY t_reader,
    p_fields  OUT NOCOPY t_fields
  ) RETURN BOOLEAN IS
    l_line  VARCHAR2(32767);
  BEGIN
    LOOP
      BEGIN
        UTL_FILE.GET_LINE(p_reader.handle, l_line);
      EXCEPTION
        WHEN NO_DATA_FOUND THEN
          RETURN FALSE;
      END;
      l_line := strip_line_end(l_line);
      IF l_line IS NOT NULL THEN
        p_fields := split(l_line, p_reader.separator, p_reader.quote);
        RETURN TRUE;
      END IF;
    END LOOP;
  END next_row;

  FUNCTION column_index (
    p_reader  IN t_reader,
    p_column  IN VARCHAR2
  ) RETURN PLS_INTEGER IS
  BEGIN
    IF NOT p_reader.header.EXISTS(p_column) THEN
      RAISE_APPLICATION_ERROR(-20001,
        'Column "' || p_column || '" is not in the header of ' || p_reader.file_name);
    END IF;
    RETURN p_reader.header(p_column);
  END column_index;

  FUNCTION field (
    p_reader  IN t_reader,
    p_fields  IN t_fields,
    p_column  IN VARCHAR2
  ) RETURN VARCHAR2 IS
    l_index  PLS_INTEGER := column_index(p_reader, p_column);
  BEGIN
    -- A row may end early when its last fields are empty.
    IF p_fields.EXISTS(l_index) THEN
      RETURN p_fields(l_index);
    END IF;
    RETURN NULL;
  END field;

  PROCEDURE close_file (p_reader IN OUT NOCOPY t_reader) IS
  BEGIN
    IF UTL_FILE.IS_OPEN(p_reader.handle) THEN
      UTL_FILE.FCLOSE(p_reader.handle);
    END IF;
  END close_file;
END csv_parser;
/
