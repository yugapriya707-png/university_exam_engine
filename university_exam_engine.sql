/* =====================================================================
   PROJECT 07 : UNIVERSITY EXAMINATION, RESULTS & ACADEMIC PROGRESSION ENGINE
   Platform   : MySQL 8.0.19+ (MySQL Workbench)  -  ONE FILE, RUN ONCE
   ---------------------------------------------------------------------
   HOW TO RUN (MySQL Workbench)
     1. Open your connection, File > Open SQL Script > this file.
     2. Edit > Preferences > SQL Editor: untick "Safe Updates", reconnect.
     3. Press the lightning bolt (Ctrl+Shift+Enter) to run the WHOLE file
        (takes a few seconds).
     4. Read the result tabs: the first one is the test report (all PASS).
   WARNING: PART 0 drops and recreates database university_engine.

   ORACLE PL/SQL  ->  MYSQL EQUIVALENTS USED HERE
     PKG_REGISTRATION    -> registration_* procedures + fn_prereqs_missing
     PKG_EXAM_SCHEDULER  -> exam_scheduler_schedule
     PKG_MARKS_IMPORT    -> marks_import_process (+ marks_moderate)
     PKG_GPA_ENGINE      -> gpa_engine_* procedures, fn_term_gpa, fn_cgpa
     FN_TRANSCRIPT       -> fn_transcript + transcript_generate (+ view)
     FORALL SAVE EXCEPTIONS -> row loop with per-row EXIT HANDLER block:
                               bad rows are logged, good rows are saved
     Collections         -> staging table mark_import_stage
     Compound triggers   -> BEFORE INSERT / BEFORE UPDATE trigger sets
     Pipelined transcript-> result-set procedure over a view
     DBMS_SCHEDULER      -> EVENT ev_result_publication
     Allow-listed dynamic report -> report_builder_run (table-driven allow-list)
   ===================================================================== */

/* ---------------------------------------------------------------------
   PART 0 : DATABASE
   --------------------------------------------------------------------- */
DROP DATABASE IF EXISTS university_engine;
CREATE DATABASE university_engine CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci;
USE university_engine;
SET SQL_SAFE_UPDATES = 0;

/* ---------------------------------------------------------------------
   PART 1 : CORE SCHEMA
   --------------------------------------------------------------------- */
CREATE TABLE program (
  program_id  INT AUTO_INCREMENT PRIMARY KEY,
  code        VARCHAR(10) NOT NULL UNIQUE,
  name        VARCHAR(80) NOT NULL,
  min_credits INT NOT NULL            -- credits needed to be graduate-eligible
) ENGINE=InnoDB;

CREATE TABLE student (
  student_id INT AUTO_INCREMENT PRIMARY KEY,
  reg_no     VARCHAR(20) NOT NULL UNIQUE,
  full_name  VARCHAR(80) NOT NULL,
  program_id INT NOT NULL,
  status     ENUM('ACTIVE','SUSPENDED','GRADUATED') NOT NULL DEFAULT 'ACTIVE',
  CONSTRAINT fk_stu_prog FOREIGN KEY (program_id) REFERENCES program(program_id)
) ENGINE=InnoDB;

CREATE TABLE course (
  course_id    INT AUTO_INCREMENT PRIMARY KEY,
  code         VARCHAR(12) NOT NULL UNIQUE,
  title        VARCHAR(80) NOT NULL,
  credits      INT NOT NULL CHECK (credits >= 0),
  internal_max INT NOT NULL DEFAULT 40,
  exam_max     INT NOT NULL DEFAULT 60
) ENGINE=InnoDB;

CREATE TABLE prerequisite (
  course_id         INT NOT NULL,
  prereq_course_id  INT NOT NULL,
  min_grade_points  DECIMAL(3,2) NOT NULL DEFAULT 1.00,
  PRIMARY KEY (course_id, prereq_course_id),
  CONSTRAINT fk_pre_c  FOREIGN KEY (course_id)        REFERENCES course(course_id),
  CONSTRAINT fk_pre_p  FOREIGN KEY (prereq_course_id) REFERENCES course(course_id)
) ENGINE=InnoDB;

/* versioned grading rules: a version is a set of grade bands */
CREATE TABLE grade_version (
  version_id     INT AUTO_INCREMENT PRIMARY KEY,
  label          VARCHAR(40) NOT NULL,
  effective_from DATE NOT NULL
) ENGINE=InnoDB;

CREATE TABLE grade_rule (
  rule_id      INT AUTO_INCREMENT PRIMARY KEY,
  version_id   INT NOT NULL,
  grade        VARCHAR(3) NOT NULL,
  min_total    DECIMAL(5,2) NOT NULL,       -- band starts here, ends where the next band starts
  grade_points DECIMAL(3,2) NOT NULL,
  UNIQUE KEY uq_rule (version_id, min_total),
  CONSTRAINT fk_gr_ver FOREIGN KEY (version_id) REFERENCES grade_version(version_id)
) ENGINE=InnoDB;

CREATE TABLE term (
  term_id           INT AUTO_INCREMENT PRIMARY KEY,
  code              VARCHAR(12) NOT NULL UNIQUE,
  start_date        DATE NOT NULL,
  end_date          DATE NOT NULL,
  status            ENUM('PLANNED','OPEN','CLOSED') NOT NULL DEFAULT 'OPEN',
  grade_version_id  INT NOT NULL,
  result_publish_at DATETIME NULL,
  CONSTRAINT fk_term_gv FOREIGN KEY (grade_version_id) REFERENCES grade_version(version_id)
) ENGINE=InnoDB;

CREATE TABLE section (
  section_id     INT AUTO_INCREMENT PRIMARY KEY,
  section_code   VARCHAR(30) NOT NULL UNIQUE,
  course_id      INT NOT NULL,
  term_id        INT NOT NULL,
  capacity       INT NOT NULL CHECK (capacity > 0),
  enrolled_count INT NOT NULL DEFAULT 0,
  day_of_week    TINYINT NOT NULL CHECK (day_of_week BETWEEN 1 AND 5),
  start_time     TIME NOT NULL,
  end_time       TIME NOT NULL,
  CONSTRAINT fk_sec_course FOREIGN KEY (course_id) REFERENCES course(course_id),
  CONSTRAINT fk_sec_term   FOREIGN KEY (term_id)   REFERENCES term(term_id)
) ENGINE=InnoDB;

CREATE TABLE enrollment (
  enrollment_id INT AUTO_INCREMENT PRIMARY KEY,
  student_id    INT NOT NULL,
  section_id    INT NOT NULL,
  status        ENUM('ENROLLED','DROPPED') NOT NULL DEFAULT 'ENROLLED',
  enrolled_at   DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
  active_flag   TINYINT GENERATED ALWAYS AS (IF(status = 'ENROLLED', 1, NULL)) STORED,
  UNIQUE KEY uq_enr_active (student_id, section_id, active_flag),   -- one live seat per student+section
  KEY ix_enr_section (section_id, status),
  CONSTRAINT fk_enr_stu FOREIGN KEY (student_id) REFERENCES student(student_id),
  CONSTRAINT fk_enr_sec FOREIGN KEY (section_id) REFERENCES section(section_id)
) ENGINE=InnoDB;

CREATE TABLE exam_slot (
  slot_id    INT AUTO_INCREMENT PRIMARY KEY,
  section_id INT NOT NULL UNIQUE,
  exam_date  DATE NOT NULL,
  start_time TIME NOT NULL,
  end_time   TIME NOT NULL,
  venue      VARCHAR(20) NOT NULL,
  CONSTRAINT fk_slot_sec FOREIGN KEY (section_id) REFERENCES section(section_id)
) ENGINE=InnoDB;

CREATE TABLE mark_entry (
  enrollment_id  INT PRIMARY KEY,
  internal_marks DECIMAL(5,2) NOT NULL,
  exam_marks     DECIMAL(5,2) NOT NULL,
  moderation_adj DECIMAL(5,2) NOT NULL DEFAULT 0,
  moderated_by   VARCHAR(40) NULL,
  total_marks    DECIMAL(5,2) GENERATED ALWAYS AS
                 (LEAST(100, GREATEST(0, internal_marks + exam_marks + moderation_adj))) STORED,
  updated_at     TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  CONSTRAINT fk_mark_enr FOREIGN KEY (enrollment_id) REFERENCES enrollment(enrollment_id)
) ENGINE=InnoDB;

CREATE TABLE result (
  result_id        INT AUTO_INCREMENT PRIMARY KEY,
  enrollment_id    INT NOT NULL UNIQUE,
  total_marks      DECIMAL(5,2) NOT NULL,
  grade            VARCHAR(3) NOT NULL,
  grade_points     DECIMAL(3,2) NOT NULL,
  grade_version_id INT NOT NULL,                  -- the rule version actually used (kept forever)
  status           ENUM('DRAFT','APPROVED','PUBLISHED') NOT NULL DEFAULT 'DRAFT',
  computed_at      DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
  approved_by      VARCHAR(40) NULL,
  published_at     DATETIME NULL,
  CONSTRAINT fk_res_enr FOREIGN KEY (enrollment_id)    REFERENCES enrollment(enrollment_id),
  CONSTRAINT fk_res_gv  FOREIGN KEY (grade_version_id) REFERENCES grade_version(version_id)
) ENGINE=InnoDB;

CREATE TABLE correction_request (
  req_id        INT AUTO_INCREMENT PRIMARY KEY,
  result_id     INT NOT NULL,
  new_total     DECIMAL(5,2) NOT NULL,
  reason        VARCHAR(200) NOT NULL,
  requested_by  VARCHAR(40) NOT NULL,
  status        ENUM('PENDING','APPROVED','REJECTED') NOT NULL DEFAULT 'PENDING',
  decided_by    VARCHAR(40) NULL,
  decision_note VARCHAR(200) NULL,
  created_at    DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
  decided_at    DATETIME NULL,
  CONSTRAINT fk_corr_res FOREIGN KEY (result_id) REFERENCES result(result_id)
) ENGINE=InnoDB;

CREATE TABLE result_audit (
  audit_id   INT AUTO_INCREMENT PRIMARY KEY,
  result_id  INT NOT NULL,
  action     VARCHAR(30) NOT NULL,
  old_total  DECIMAL(5,2) NULL,
  new_total  DECIMAL(5,2) NULL,
  old_grade  VARCHAR(3) NULL,
  new_grade  VARCHAR(3) NULL,
  actor      VARCHAR(40) NULL,
  approver   VARCHAR(40) NULL,
  reason     VARCHAR(200) NULL,
  created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
  KEY ix_audit_result (result_id)
) ENGINE=InnoDB;

CREATE TABLE progression (
  progression_id INT AUTO_INCREMENT PRIMARY KEY,
  student_id     INT NOT NULL,
  term_id        INT NOT NULL,
  term_gpa       DECIMAL(4,2) NULL,
  cgpa           DECIMAL(4,2) NULL,
  credits_earned INT NOT NULL,
  decision       ENUM('PROMOTED','PROBATION','DETAINED','GRADUATE_ELIGIBLE') NOT NULL,
  decided_at     DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
  UNIQUE KEY uq_prog (student_id, term_id),
  CONSTRAINT fk_prog_stu  FOREIGN KEY (student_id) REFERENCES student(student_id),
  CONSTRAINT fk_prog_term FOREIGN KEY (term_id)    REFERENCES term(term_id)
) ENGINE=InnoDB;

/* bulk mark import: raw text staging ("collection") + rejected-row log */
CREATE TABLE mark_import_stage (
  stage_id     INT AUTO_INCREMENT PRIMARY KEY,
  batch_id     INT NOT NULL,
  line_no      INT NOT NULL,
  reg_no       VARCHAR(30) NULL,
  section_id   INT NULL,
  internal_raw VARCHAR(20) NULL,
  exam_raw     VARCHAR(20) NULL,
  KEY ix_stage_batch (batch_id, line_no)
) ENGINE=InnoDB;

CREATE TABLE import_error (
  error_id  INT AUTO_INCREMENT PRIMARY KEY,
  batch_id  INT NOT NULL,
  line_no   INT NOT NULL,
  raw_line  VARCHAR(120) NULL,
  error_msg VARCHAR(250) NOT NULL
) ENGINE=InnoDB;

/* allow-list for the dynamic report builder: only these columns can ever be selected */
CREATE TABLE report_column_allowlist (
  col_name VARCHAR(30) PRIMARY KEY,
  sql_expr VARCHAR(100) NOT NULL
) ENGINE=InnoDB;
INSERT INTO report_column_allowlist VALUES
  ('reg_no','st.reg_no'), ('student_name','st.full_name'), ('program','pr.code'),
  ('course_code','c.code'), ('course_title','c.title'), ('credits','c.credits'),
  ('term','t.code'), ('section','s.section_code'), ('total_marks','r.total_marks'),
  ('grade','r.grade'), ('grade_points','r.grade_points'), ('result_status','r.status'),
  ('grade_version','r.grade_version_id');

CREATE TABLE test_result (
  test_no  INT AUTO_INCREMENT PRIMARY KEY,
  scenario VARCHAR(80)  NOT NULL,
  outcome  VARCHAR(6)   NOT NULL,
  detail   VARCHAR(250) NULL
) ENGINE=InnoDB;

/* ---------------------------------------------------------------------
   PART 2 : TRIGGERS  (rules enforced inside the database)
   --------------------------------------------------------------------- */
DELIMITER $$

/* capacity + timetable clash + exam overlap (the "compound trigger" rules).
   The section row is locked FOR UPDATE and enrolled_count is read with a
   locking read, so two students racing for the final seat are serialised. */
CREATE TRIGGER trg_enr_bi BEFORE INSERT ON enrollment FOR EACH ROW
BEGIN
  DECLARE v_cap  INT;
  DECLARE v_cnt  INT;
  DECLARE v_term INT;
  DECLARE v_day  TINYINT;
  DECLARE v_st   TIME;
  DECLARE v_en   TIME;
  IF NEW.status = 'ENROLLED' THEN
    SELECT capacity, enrolled_count, term_id, day_of_week, start_time, end_time
      INTO v_cap, v_cnt, v_term, v_day, v_st, v_en
      FROM section WHERE section_id = NEW.section_id FOR UPDATE;
    IF v_cap IS NULL THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Section not found';
    END IF;
    IF v_cnt >= v_cap THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Section capacity exceeded';
    END IF;
    IF EXISTS (SELECT 1 FROM enrollment e JOIN section s ON s.section_id = e.section_id
                WHERE e.student_id = NEW.student_id AND e.status = 'ENROLLED'
                  AND s.term_id = v_term AND s.day_of_week = v_day
                  AND s.start_time < v_en AND s.end_time > v_st) THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Timetable clash with an existing enrollment';
    END IF;
    IF EXISTS (SELECT 1
                 FROM exam_slot xn
                 JOIN enrollment e ON e.student_id = NEW.student_id AND e.status = 'ENROLLED'
                 JOIN section s ON s.section_id = e.section_id AND s.term_id = v_term
                 JOIN exam_slot x ON x.section_id = s.section_id
                WHERE xn.section_id = NEW.section_id
                  AND x.exam_date = xn.exam_date
                  AND x.start_time < xn.end_time AND x.end_time > xn.start_time) THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Exam slots overlap for this student';
    END IF;
  END IF;
END$$

CREATE TRIGGER trg_enr_ai AFTER INSERT ON enrollment FOR EACH ROW
BEGIN
  IF NEW.status = 'ENROLLED' THEN
    UPDATE section SET enrolled_count = enrolled_count + 1 WHERE section_id = NEW.section_id;
  END IF;
END$$

CREATE TRIGGER trg_enr_au AFTER UPDATE ON enrollment FOR EACH ROW
BEGIN
  IF OLD.status = 'ENROLLED' AND NEW.status <> 'ENROLLED' THEN
    UPDATE section SET enrolled_count = enrolled_count - 1 WHERE section_id = NEW.section_id;
  END IF;
END$$

CREATE TRIGGER trg_section_bu BEFORE UPDATE ON section FOR EACH ROW
BEGIN
  IF NEW.end_time <= NEW.start_time THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Section end_time must be after start_time';
  END IF;
END$$

/* marks: range check per course + frozen once results are published */
CREATE TRIGGER trg_mark_bi BEFORE INSERT ON mark_entry FOR EACH ROW
BEGIN
  DECLARE v_imax INT;
  DECLARE v_emax INT;
  IF EXISTS (SELECT 1 FROM result WHERE enrollment_id = NEW.enrollment_id AND status = 'PUBLISHED') THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Marks are frozen: result already published';
  END IF;
  SET v_imax = (SELECT c.internal_max FROM enrollment e JOIN section s ON s.section_id = e.section_id
                  JOIN course c ON c.course_id = s.course_id WHERE e.enrollment_id = NEW.enrollment_id);
  SET v_emax = (SELECT c.exam_max FROM enrollment e JOIN section s ON s.section_id = e.section_id
                  JOIN course c ON c.course_id = s.course_id WHERE e.enrollment_id = NEW.enrollment_id);
  IF NEW.internal_marks < 0 OR NEW.internal_marks > v_imax THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Internal marks out of range for this course';
  END IF;
  IF NEW.exam_marks < 0 OR NEW.exam_marks > v_emax THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Exam marks out of range for this course';
  END IF;
END$$

CREATE TRIGGER trg_mark_bu BEFORE UPDATE ON mark_entry FOR EACH ROW
BEGIN
  DECLARE v_imax INT;
  DECLARE v_emax INT;
  IF EXISTS (SELECT 1 FROM result WHERE enrollment_id = OLD.enrollment_id AND status = 'PUBLISHED') THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Marks are frozen: result already published';
  END IF;
  SET v_imax = (SELECT c.internal_max FROM enrollment e JOIN section s ON s.section_id = e.section_id
                  JOIN course c ON c.course_id = s.course_id WHERE e.enrollment_id = NEW.enrollment_id);
  SET v_emax = (SELECT c.exam_max FROM enrollment e JOIN section s ON s.section_id = e.section_id
                  JOIN course c ON c.course_id = s.course_id WHERE e.enrollment_id = NEW.enrollment_id);
  IF NEW.internal_marks < 0 OR NEW.internal_marks > v_imax THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Internal marks out of range for this course';
  END IF;
  IF NEW.exam_marks < 0 OR NEW.exam_marks > v_emax THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Exam marks out of range for this course';
  END IF;
END$$

/* published results are immutable, except through the audited correction
   procedure (which sets the session flag @correction_ctx for one statement) */
CREATE TRIGGER trg_result_bu BEFORE UPDATE ON result FOR EACH ROW
BEGIN
  IF OLD.status = 'PUBLISHED' THEN
    IF @correction_ctx IS NULL THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Published results are immutable: use an audited correction';
    END IF;
    IF NEW.status <> 'PUBLISHED' THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'A published result cannot be unpublished';
    END IF;
  END IF;
  IF NEW.status = 'PUBLISHED' AND OLD.status <> 'PUBLISHED' AND OLD.status <> 'APPROVED' THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Result must be approved before publication';
  END IF;
END$$

CREATE TRIGGER trg_result_bd BEFORE DELETE ON result FOR EACH ROW
BEGIN
  IF OLD.status = 'PUBLISHED' THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Published results cannot be deleted';
  END IF;
END$$

CREATE TRIGGER trg_result_au AFTER UPDATE ON result FOR EACH ROW
BEGIN
  IF OLD.status <> NEW.status THEN
    INSERT INTO result_audit (result_id, action, old_total, new_total, old_grade, new_grade, actor, approver, reason)
    VALUES (NEW.result_id, CONCAT('STATUS_', NEW.status), OLD.total_marks, NEW.total_marks, OLD.grade, NEW.grade,
            NULL, NEW.approved_by, CONCAT(OLD.status, ' -> ', NEW.status));
  END IF;
END$$

/* ---------------------------------------------------------------------
   PART 3 : HELPER + RULE FUNCTIONS
   --------------------------------------------------------------------- */
CREATE FUNCTION fn_stu(p_reg VARCHAR(20)) RETURNS INT READS SQL DATA
  RETURN (SELECT student_id FROM student WHERE reg_no = p_reg)$$

CREATE FUNCTION fn_sec(p_code VARCHAR(30)) RETURNS INT READS SQL DATA
  RETURN (SELECT section_id FROM section WHERE section_code = p_code)$$

/* number of prerequisites NOT yet satisfied (published result, not F, points >= minimum) */
CREATE FUNCTION fn_prereqs_missing(p_student INT, p_course INT) RETURNS INT READS SQL DATA
  RETURN (SELECT COUNT(*) FROM prerequisite p
           WHERE p.course_id = p_course
             AND NOT EXISTS (SELECT 1 FROM result r
                               JOIN enrollment e ON e.enrollment_id = r.enrollment_id
                               JOIN section s ON s.section_id = e.section_id
                              WHERE e.student_id = p_student
                                AND s.course_id = p.prereq_course_id
                                AND r.status = 'PUBLISHED'
                                AND r.grade <> 'F'
                                AND r.grade_points >= p.min_grade_points))$$

/* GPA edge cases: no results or only zero-credit courses => NULL (never divide by zero) */
CREATE FUNCTION fn_term_gpa(p_student INT, p_term INT) RETURNS DECIMAL(4,2) READS SQL DATA
  RETURN (SELECT ROUND(SUM(r.grade_points * c.credits) / NULLIF(SUM(c.credits), 0), 2)
            FROM result r
            JOIN enrollment e ON e.enrollment_id = r.enrollment_id
            JOIN section s ON s.section_id = e.section_id
            JOIN course c ON c.course_id = s.course_id
           WHERE e.student_id = p_student AND s.term_id = p_term AND r.status = 'PUBLISHED')$$

/* cumulative GPA: repeated courses count once, using the BEST attempt */
CREATE FUNCTION fn_cgpa(p_student INT) RETURNS DECIMAL(4,2) READS SQL DATA
  RETURN (SELECT ROUND(SUM(b.pts * b.credits) / NULLIF(SUM(b.credits), 0), 2)
            FROM (SELECT c.course_id, c.credits, MAX(r.grade_points) AS pts
                    FROM result r
                    JOIN enrollment e ON e.enrollment_id = r.enrollment_id
                    JOIN section s ON s.section_id = e.section_id
                    JOIN course c ON c.course_id = s.course_id
                   WHERE e.student_id = p_student AND r.status = 'PUBLISHED'
                   GROUP BY c.course_id, c.credits) b)$$

CREATE FUNCTION fn_credits_earned(p_student INT) RETURNS INT READS SQL DATA
  RETURN COALESCE((SELECT SUM(b.credits)
                     FROM (SELECT c.course_id, c.credits
                             FROM result r
                             JOIN enrollment e ON e.enrollment_id = r.enrollment_id
                             JOIN section s ON s.section_id = e.section_id
                             JOIN course c ON c.course_id = s.course_id
                            WHERE e.student_id = p_student AND r.status = 'PUBLISHED'
                            GROUP BY c.course_id, c.credits
                           HAVING MAX(r.grade_points) > 0) b), 0)$$

/* ---------------------------------------------------------------------
   PART 4 : PKG_REGISTRATION
   --------------------------------------------------------------------- */
CREATE PROCEDURE registration_enroll(
  IN p_student_id INT, IN p_section_id INT, IN p_hold_seconds INT, OUT p_enrollment_id INT)
BEGIN
  DECLARE v_course INT;
  DECLARE v_term INT;
  DECLARE v_term_status VARCHAR(10);
  DECLARE v_stu_status VARCHAR(12);
  DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;

  SET p_enrollment_id = NULL;
  START TRANSACTION;
  SET v_stu_status  = (SELECT status FROM student WHERE student_id = p_student_id);
  SET v_course      = (SELECT course_id FROM section WHERE section_id = p_section_id);
  SET v_term        = (SELECT term_id   FROM section WHERE section_id = p_section_id);
  SET v_term_status = (SELECT status FROM term WHERE term_id = v_term);
  IF v_stu_status IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Student not found';
  END IF;
  IF v_course IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Section not found';
  END IF;
  IF v_stu_status <> 'ACTIVE' THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Student is not ACTIVE';
  END IF;
  IF v_term_status <> 'OPEN' THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Registration is closed for this term';
  END IF;
  IF fn_prereqs_missing(p_student_id, v_course) > 0 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Prerequisites not met';
  END IF;
  IF EXISTS (SELECT 1 FROM enrollment e JOIN section s ON s.section_id = e.section_id
              WHERE e.student_id = p_student_id AND e.status = 'ENROLLED'
                AND s.course_id = v_course AND s.term_id = v_term) THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Already registered for this course in this term';
  END IF;

  INSERT INTO enrollment (student_id, section_id, status) VALUES (p_student_id, p_section_id, 'ENROLLED');
  SET p_enrollment_id = LAST_INSERT_ID();
  IF COALESCE(p_hold_seconds, 0) > 0 THEN DO SLEEP(p_hold_seconds); END IF;   -- demo only: keeps the seat lock
  COMMIT;
END$$

CREATE PROCEDURE registration_drop(IN p_enrollment_id INT)
BEGIN
  DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
  START TRANSACTION;
  IF EXISTS (SELECT 1 FROM mark_entry WHERE enrollment_id = p_enrollment_id) THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Cannot drop: marks already recorded';
  END IF;
  UPDATE enrollment SET status = 'DROPPED' WHERE enrollment_id = p_enrollment_id AND status = 'ENROLLED';
  IF ROW_COUNT() = 0 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'No active enrollment to drop';
  END IF;
  COMMIT;
END$$

/* ---------------------------------------------------------------------
   PART 5 : PKG_EXAM_SCHEDULER
   --------------------------------------------------------------------- */
CREATE PROCEDURE exam_scheduler_schedule(
  IN p_section_id INT, IN p_date DATE, IN p_start TIME, IN p_end TIME, IN p_venue VARCHAR(20))
BEGIN
  DECLARE v_clash INT;
  DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
  IF p_start >= p_end THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Exam end time must be after start time';
  END IF;
  START TRANSACTION;
  IF EXISTS (SELECT 1 FROM exam_slot x
              WHERE x.section_id <> p_section_id AND x.venue = p_venue AND x.exam_date = p_date
                AND x.start_time < p_end AND x.end_time > p_start) THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Venue already booked for an overlapping exam';
  END IF;
  /* students of this section who already sit another overlapping exam in the same term */
  SET v_clash = (SELECT COUNT(DISTINCT e.student_id)
                   FROM enrollment e
                   JOIN section s1 ON s1.section_id = e.section_id
                   JOIN enrollment e2 ON e2.student_id = e.student_id AND e2.status = 'ENROLLED'
                                     AND e2.section_id <> e.section_id
                   JOIN section s2 ON s2.section_id = e2.section_id AND s2.term_id = s1.term_id
                   JOIN exam_slot x ON x.section_id = s2.section_id
                  WHERE e.section_id = p_section_id AND e.status = 'ENROLLED'
                    AND x.exam_date = p_date AND x.start_time < p_end AND x.end_time > p_start);
  IF v_clash > 0 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Exam clash: at least one enrolled student has an overlapping exam';
  END IF;
  IF EXISTS (SELECT 1 FROM exam_slot WHERE section_id = p_section_id) THEN
    UPDATE exam_slot SET exam_date = p_date, start_time = p_start, end_time = p_end, venue = p_venue
     WHERE section_id = p_section_id;
  ELSE
    INSERT INTO exam_slot (section_id, exam_date, start_time, end_time, venue)
    VALUES (p_section_id, p_date, p_start, p_end, p_venue);
  END IF;
  COMMIT;
END$$

/* ---------------------------------------------------------------------
   PART 6 : PKG_MARKS_IMPORT
   Each stage row runs in its own block with an EXIT HANDLER: a bad row is
   logged to import_error and the loop continues (FORALL ... SAVE EXCEPTIONS).
   --------------------------------------------------------------------- */
CREATE PROCEDURE marks_import_process(IN p_batch_id INT, OUT p_loaded INT, OUT p_rejected INT)
BEGIN
  DECLARE v_done TINYINT DEFAULT 0;
  DECLARE v_line INT;
  DECLARE v_reg VARCHAR(30);
  DECLARE v_sec INT;
  DECLARE v_int_raw VARCHAR(20);
  DECLARE v_exam_raw VARCHAR(20);
  DECLARE cur CURSOR FOR
    SELECT line_no, reg_no, section_id, internal_raw, exam_raw
      FROM mark_import_stage WHERE batch_id = p_batch_id ORDER BY line_no;
  DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done = 1;

  SET p_loaded = 0;
  SET p_rejected = 0;
  DELETE FROM import_error WHERE batch_id = p_batch_id;

  OPEN cur;
  row_loop: LOOP
    FETCH cur INTO v_line, v_reg, v_sec, v_int_raw, v_exam_raw;
    IF v_done = 1 THEN LEAVE row_loop; END IF;
    BEGIN
      DECLARE v_msg VARCHAR(250);
      DECLARE v_enr INT;
      DECLARE v_int DECIMAL(5,2);
      DECLARE v_exam DECIMAL(5,2);
      DECLARE EXIT HANDLER FOR SQLEXCEPTION
      BEGIN
        GET DIAGNOSTICS CONDITION 1 v_msg = MESSAGE_TEXT;
        INSERT INTO import_error (batch_id, line_no, raw_line, error_msg)
        VALUES (p_batch_id, v_line, CONCAT_WS(',', v_reg, v_sec, v_int_raw, v_exam_raw), v_msg);
        SET p_rejected = p_rejected + 1;
      END;

      IF v_reg IS NULL OR TRIM(v_reg) = '' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Missing registration number';
      END IF;
      IF COALESCE(v_int_raw,'') NOT REGEXP '^[0-9]{1,3}([.][0-9]{1,2})?$'
         OR COALESCE(v_exam_raw,'') NOT REGEXP '^[0-9]{1,3}([.][0-9]{1,2})?$' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Malformed or negative mark value';
      END IF;
      SET v_enr = (SELECT e.enrollment_id FROM enrollment e JOIN student st ON st.student_id = e.student_id
                    WHERE st.reg_no = TRIM(v_reg) AND e.section_id = v_sec AND e.status = 'ENROLLED' LIMIT 1);
      IF v_enr IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Student is not enrolled in this section';
      END IF;
      SET v_int  = CAST(v_int_raw  AS DECIMAL(5,2));
      SET v_exam = CAST(v_exam_raw AS DECIMAL(5,2));
      IF EXISTS (SELECT 1 FROM mark_entry WHERE enrollment_id = v_enr) THEN
        UPDATE mark_entry SET internal_marks = v_int, exam_marks = v_exam WHERE enrollment_id = v_enr;
      ELSE
        INSERT INTO mark_entry (enrollment_id, internal_marks, exam_marks) VALUES (v_enr, v_int, v_exam);
      END IF;
      SET p_loaded = p_loaded + 1;
    END;
  END LOOP;
  CLOSE cur;
END$$

CREATE PROCEDURE marks_moderate(IN p_section_id INT, IN p_reg_no VARCHAR(20), IN p_adj DECIMAL(5,2), IN p_by VARCHAR(40))
BEGIN
  DECLARE v_enr INT;
  DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
  IF p_adj IS NULL OR ABS(p_adj) > 10 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Moderation adjustment must be within +/-10 marks';
  END IF;
  START TRANSACTION;
  SET v_enr = (SELECT e.enrollment_id FROM enrollment e JOIN student st ON st.student_id = e.student_id
                WHERE st.reg_no = p_reg_no AND e.section_id = p_section_id AND e.status = 'ENROLLED' LIMIT 1);
  IF v_enr IS NULL OR NOT EXISTS (SELECT 1 FROM mark_entry WHERE enrollment_id = v_enr) THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'No marks to moderate for this student/section';
  END IF;
  UPDATE mark_entry SET moderation_adj = p_adj, moderated_by = p_by WHERE enrollment_id = v_enr;
  COMMIT;
END$$

/* ---------------------------------------------------------------------
   PART 7 : PKG_GPA_ENGINE  (rule engine + bulk result processing)
   --------------------------------------------------------------------- */
CREATE PROCEDURE gpa_engine_set_term_version(IN p_term_id INT, IN p_version_id INT)
BEGIN
  IF NOT EXISTS (SELECT 1 FROM grade_version WHERE version_id = p_version_id) THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Unknown grade rule version';
  END IF;
  IF EXISTS (SELECT 1 FROM result r JOIN enrollment e ON e.enrollment_id = r.enrollment_id
               JOIN section s ON s.section_id = e.section_id
              WHERE s.term_id = p_term_id AND r.status = 'PUBLISHED') THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Term has published results: grading rules are frozen';
  END IF;
  UPDATE term SET grade_version_id = p_version_id WHERE term_id = p_term_id;
END$$

/* bulk set-based computation; PUBLISHED rows are never touched.
   Recomputing an APPROVED row sends it back to DRAFT (needs re-approval). */
CREATE PROCEDURE gpa_engine_compute_results(IN p_term_id INT, OUT p_rows INT)
BEGIN
  DECLARE v_ver INT;
  DECLARE v_upd INT DEFAULT 0;
  DECLARE v_ins INT DEFAULT 0;
  DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
  SET v_ver = (SELECT grade_version_id FROM term WHERE term_id = p_term_id);
  IF v_ver IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Term not found';
  END IF;
  START TRANSACTION;

  UPDATE result r
    JOIN enrollment e ON e.enrollment_id = r.enrollment_id AND e.status = 'ENROLLED'
    JOIN section s ON s.section_id = e.section_id AND s.term_id = p_term_id
    JOIN mark_entry m ON m.enrollment_id = r.enrollment_id
    JOIN grade_rule g ON g.version_id = v_ver
                     AND g.min_total = (SELECT MAX(g2.min_total) FROM grade_rule g2
                                         WHERE g2.version_id = v_ver AND g2.min_total <= m.total_marks)
     SET r.total_marks = m.total_marks, r.grade = g.grade, r.grade_points = g.grade_points,
         r.grade_version_id = v_ver, r.status = 'DRAFT', r.approved_by = NULL, r.computed_at = NOW()
   WHERE r.status IN ('DRAFT','APPROVED');
  SET v_upd = ROW_COUNT();

  INSERT INTO result (enrollment_id, total_marks, grade, grade_points, grade_version_id, status)
  SELECT m.enrollment_id, m.total_marks, g.grade, g.grade_points, v_ver, 'DRAFT'
    FROM mark_entry m
    JOIN enrollment e ON e.enrollment_id = m.enrollment_id AND e.status = 'ENROLLED'
    JOIN section s ON s.section_id = e.section_id AND s.term_id = p_term_id
    JOIN grade_rule g ON g.version_id = v_ver
                     AND g.min_total = (SELECT MAX(g2.min_total) FROM grade_rule g2
                                         WHERE g2.version_id = v_ver AND g2.min_total <= m.total_marks)
   WHERE NOT EXISTS (SELECT 1 FROM result r WHERE r.enrollment_id = m.enrollment_id);
  SET v_ins = ROW_COUNT();

  COMMIT;
  SET p_rows = v_upd + v_ins;
END$$

CREATE PROCEDURE result_approve(IN p_term_id INT, IN p_approver VARCHAR(40))
BEGIN
  DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
  IF p_approver IS NULL OR TRIM(p_approver) = '' THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Approver is required';
  END IF;
  START TRANSACTION;
  UPDATE result r
    JOIN enrollment e ON e.enrollment_id = r.enrollment_id
    JOIN section s ON s.section_id = e.section_id
     SET r.status = 'APPROVED', r.approved_by = p_approver
   WHERE s.term_id = p_term_id AND r.status = 'DRAFT';
  IF ROW_COUNT() = 0 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'No DRAFT results to approve';
  END IF;
  COMMIT;
END$$

CREATE PROCEDURE result_publish(IN p_term_id INT)
BEGIN
  DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
  START TRANSACTION;
  IF EXISTS (SELECT 1 FROM result r JOIN enrollment e ON e.enrollment_id = r.enrollment_id
               JOIN section s ON s.section_id = e.section_id
              WHERE s.term_id = p_term_id AND r.status = 'DRAFT') THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Term still has DRAFT results awaiting approval';
  END IF;
  UPDATE result r
    JOIN enrollment e ON e.enrollment_id = r.enrollment_id
    JOIN section s ON s.section_id = e.section_id
     SET r.status = 'PUBLISHED', r.published_at = NOW()
   WHERE s.term_id = p_term_id AND r.status = 'APPROVED';
  IF ROW_COUNT() = 0 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Nothing approved to publish';
  END IF;
  COMMIT;
END$$

/* scheduler entry point: publishes every approved term whose publish time has arrived */
CREATE PROCEDURE result_publish_due(OUT p_terms_published INT)
BEGIN
  DECLARE v_done TINYINT DEFAULT 0;
  DECLARE v_term INT;
  DECLARE cur CURSOR FOR
    SELECT term_id FROM term WHERE result_publish_at IS NOT NULL AND result_publish_at <= NOW() ORDER BY term_id;
  DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done = 1;
  SET p_terms_published = 0;
  OPEN cur;
  t_loop: LOOP
    FETCH cur INTO v_term;
    IF v_done = 1 THEN LEAVE t_loop; END IF;
    BEGIN
      DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN END;     -- not approved yet / nothing to do: skip this term
      CALL result_publish(v_term);
      SET p_terms_published = p_terms_published + 1;
    END;
  END LOOP;
  CLOSE cur;
END$$

/* audited correction of a PUBLISHED result: request -> different person decides */
CREATE PROCEDURE result_correction_request(
  IN p_result_id INT, IN p_new_total DECIMAL(5,2), IN p_reason VARCHAR(200), IN p_by VARCHAR(40), OUT p_req_id INT)
BEGIN
  DECLARE v_old DECIMAL(5,2);
  DECLARE v_grade VARCHAR(3);
  DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
  START TRANSACTION;
  SET v_old   = (SELECT total_marks FROM result WHERE result_id = p_result_id AND status = 'PUBLISHED');
  SET v_grade = (SELECT grade FROM result WHERE result_id = p_result_id);
  IF v_old IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Only PUBLISHED results can be corrected';
  END IF;
  IF p_new_total IS NULL OR p_new_total < 0 OR p_new_total > 100 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'New total must be between 0 and 100';
  END IF;
  IF p_reason IS NULL OR CHAR_LENGTH(TRIM(p_reason)) < 5 OR p_by IS NULL OR TRIM(p_by) = '' THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'A reason (5+ characters) and requester are required';
  END IF;
  IF EXISTS (SELECT 1 FROM correction_request WHERE result_id = p_result_id AND status = 'PENDING') THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'A correction is already pending for this result';
  END IF;
  INSERT INTO correction_request (result_id, new_total, reason, requested_by)
  VALUES (p_result_id, p_new_total, p_reason, p_by);
  SET p_req_id = LAST_INSERT_ID();
  INSERT INTO result_audit (result_id, action, old_total, new_total, old_grade, actor, reason)
  VALUES (p_result_id, 'CORRECTION_REQUESTED', v_old, p_new_total, v_grade, p_by, p_reason);
  COMMIT;
END$$

CREATE PROCEDURE result_correction_decide(
  IN p_req_id INT, IN p_decider VARCHAR(40), IN p_approve TINYINT, IN p_note VARCHAR(200))
BEGIN
  DECLARE v_status VARCHAR(10);
  DECLARE v_result INT;
  DECLARE v_new DECIMAL(5,2);
  DECLARE v_by VARCHAR(40);
  DECLARE v_ver INT;
  DECLARE v_old DECIMAL(5,2);
  DECLARE v_old_grade VARCHAR(3);
  DECLARE v_grade VARCHAR(3);
  DECLARE v_points DECIMAL(3,2);
  DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN SET @correction_ctx = NULL; ROLLBACK; RESIGNAL; END;

  START TRANSACTION;
  SET v_status = (SELECT status FROM correction_request WHERE req_id = p_req_id FOR UPDATE);
  IF v_status IS NULL OR v_status <> 'PENDING' THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Correction request not found or already decided';
  END IF;
  SELECT result_id, new_total, requested_by INTO v_result, v_new, v_by
    FROM correction_request WHERE req_id = p_req_id;
  IF p_decider IS NULL OR TRIM(p_decider) = '' OR p_decider = v_by THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Approver must be a different person from the requester';
  END IF;
  SELECT total_marks, grade, grade_version_id INTO v_old, v_old_grade, v_ver
    FROM result WHERE result_id = v_result FOR UPDATE;

  IF p_approve = 1 THEN
    /* the result keeps ITS original grade-rule version, even if newer versions exist */
    SET v_grade  = (SELECT grade FROM grade_rule WHERE version_id = v_ver
                     AND min_total = (SELECT MAX(min_total) FROM grade_rule WHERE version_id = v_ver AND min_total <= v_new));
    SET v_points = (SELECT grade_points FROM grade_rule WHERE version_id = v_ver
                     AND min_total = (SELECT MAX(min_total) FROM grade_rule WHERE version_id = v_ver AND min_total <= v_new));
    SET @correction_ctx = 1;
    UPDATE result SET total_marks = v_new, grade = v_grade, grade_points = v_points WHERE result_id = v_result;
    SET @correction_ctx = NULL;
    UPDATE correction_request SET status = 'APPROVED', decided_by = p_decider, decision_note = p_note, decided_at = NOW()
     WHERE req_id = p_req_id;
    INSERT INTO result_audit (result_id, action, old_total, new_total, old_grade, new_grade, actor, approver, reason)
    VALUES (v_result, 'CORRECTION_APPLIED', v_old, v_new, v_old_grade, v_grade, v_by, p_decider, p_note);
  ELSE
    UPDATE correction_request SET status = 'REJECTED', decided_by = p_decider, decision_note = p_note, decided_at = NOW()
     WHERE req_id = p_req_id;
    INSERT INTO result_audit (result_id, action, old_total, new_total, old_grade, actor, approver, reason)
    VALUES (v_result, 'CORRECTION_REJECTED', v_old, v_new, v_old_grade, v_by, p_decider, p_note);
  END IF;
  COMMIT;
END$$

/* progression decision per student for a term (reads PUBLISHED results only) */
CREATE PROCEDURE gpa_engine_decide_progression(IN p_term_id INT, OUT p_students INT)
BEGIN
  DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
  START TRANSACTION;
  DELETE FROM progression WHERE term_id = p_term_id;
  INSERT INTO progression (student_id, term_id, term_gpa, cgpa, credits_earned, decision)
  SELECT d.student_id, p_term_id, d.tg, d.cg, d.ce,
         CASE WHEN d.cg >= 2.00 AND d.ce >= pr.min_credits THEN 'GRADUATE_ELIGIBLE'
              WHEN d.cg >= 2.00 THEN 'PROMOTED'
              WHEN d.cg >= 1.00 THEN 'PROBATION'
              ELSE 'DETAINED' END
    FROM (SELECT st.student_id, st.program_id,
                 fn_term_gpa(st.student_id, p_term_id) AS tg,
                 fn_cgpa(st.student_id) AS cg,
                 fn_credits_earned(st.student_id) AS ce
            FROM student st
           WHERE EXISTS (SELECT 1 FROM result r JOIN enrollment e ON e.enrollment_id = r.enrollment_id
                           JOIN section s ON s.section_id = e.section_id
                          WHERE e.student_id = st.student_id AND s.term_id = p_term_id
                            AND r.status = 'PUBLISHED')) d
    JOIN program pr ON pr.program_id = d.program_id
   WHERE d.cg IS NOT NULL;
  SET p_students = ROW_COUNT();
  COMMIT;
END$$

DELIMITER ;

/* scheduler job for result publication (created DISABLED).
   Enable:  SET GLOBAL event_scheduler = ON;  ALTER EVENT ev_result_publication ENABLE; */
CREATE EVENT ev_result_publication
  ON SCHEDULE EVERY 1 HOUR
  DISABLE
  COMMENT 'Publish approved results whose publish time has arrived'
  DO CALL result_publish_due(@ev_published);

/* ---------------------------------------------------------------------
   PART 8 : TRANSCRIPT (FN_TRANSCRIPT) + DYNAMIC REPORT BUILDER
   --------------------------------------------------------------------- */
CREATE VIEW vw_transcript_lines AS
SELECT st.student_id, st.reg_no, st.full_name, t.term_id, t.code AS term_code, t.start_date,
       c.code AS course_code, c.title AS course_title, c.credits,
       r.total_marks, r.grade, r.grade_points, r.grade_version_id
  FROM result r
  JOIN enrollment e ON e.enrollment_id = r.enrollment_id
  JOIN student st   ON st.student_id = e.student_id
  JOIN section s    ON s.section_id = e.section_id
  JOIN course c     ON c.course_id = s.course_id
  JOIN term t       ON t.term_id = s.term_id
 WHERE r.status = 'PUBLISHED';

DELIMITER $$

CREATE FUNCTION fn_transcript(p_student INT) RETURNS VARCHAR(200) READS SQL DATA
BEGIN
  DECLARE v_reg VARCHAR(20);
  DECLARE v_n INT;
  SET v_reg = (SELECT reg_no FROM student WHERE student_id = p_student);
  SET v_n   = (SELECT COUNT(*) FROM vw_transcript_lines WHERE student_id = p_student);
  RETURN CONCAT(COALESCE(v_reg, '?'), ' | courses ', v_n, ' | credits ', fn_credits_earned(p_student),
                ' | CGPA ', COALESCE(CAST(fn_cgpa(p_student) AS CHAR), 'n/a'));
END$$

/* streams the transcript (published results only) with running term GPA, then a summary row */
CREATE PROCEDURE transcript_generate(IN p_student INT)
BEGIN
  SELECT v.reg_no, v.full_name, v.term_code, v.course_code, v.course_title, v.credits,
         v.total_marks, v.grade, v.grade_points,
         ROUND(SUM(v.grade_points * v.credits) OVER (PARTITION BY v.term_id)
               / NULLIF(SUM(v.credits) OVER (PARTITION BY v.term_id), 0), 2) AS term_gpa
    FROM vw_transcript_lines v
   WHERE v.student_id = p_student
   ORDER BY v.start_date, v.course_code;
  SELECT fn_transcript(p_student) AS transcript_summary;
END$$

/* dynamic report: the SQL text is assembled only from allow-listed fragments;
   every filter VALUE is a bind variable (?). Unknown columns are rejected. */
CREATE PROCEDURE report_builder_run(
  IN p_columns VARCHAR(400), IN p_term_code VARCHAR(12), IN p_program_code VARCHAR(10),
  IN p_grade VARCHAR(3), IN p_status VARCHAR(10), IN p_min_total DECIMAL(5,2),
  IN p_order_by VARCHAR(30), IN p_direction VARCHAR(4), IN p_limit INT)
BEGIN
  DECLARE v_rest VARCHAR(400);
  DECLARE v_tok VARCHAR(60);
  DECLARE v_expr VARCHAR(100);
  DECLARE v_pos INT;
  DECLARE v_n INT DEFAULT 0;
  DECLARE v_select VARCHAR(1500) DEFAULT '';
  DECLARE v_order VARCHAR(160);
  DECLARE v_where VARCHAR(400);

  SET v_rest = TRIM(COALESCE(p_columns, ''));
  IF v_rest = '' THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'At least one column is required';
  END IF;
  WHILE v_rest <> '' DO
    SET v_pos = LOCATE(',', v_rest);
    IF v_pos = 0 THEN
      SET v_tok = TRIM(v_rest);
      SET v_rest = '';
    ELSE
      SET v_tok = TRIM(LEFT(v_rest, v_pos - 1));
      SET v_rest = TRIM(SUBSTRING(v_rest, v_pos + 1));
    END IF;
    SET v_expr = (SELECT sql_expr FROM report_column_allowlist WHERE col_name = v_tok);
    IF v_expr IS NULL THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Column is not in the allow-list';
    END IF;
    SET v_n = v_n + 1;
    IF v_n > 12 THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Too many columns requested';
    END IF;
    SET v_select = CONCAT(v_select, IF(v_select = '', '', ', '), v_expr, ' AS ', v_tok);
  END WHILE;

  IF p_order_by IS NULL THEN
    SET v_order = ' ORDER BY r.result_id';
  ELSE
    SET v_expr = (SELECT sql_expr FROM report_column_allowlist WHERE col_name = p_order_by);
    IF v_expr IS NULL THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Order column is not in the allow-list';
    END IF;
    SET v_order = CONCAT(' ORDER BY ', v_expr, IF(UPPER(COALESCE(p_direction,'ASC')) = 'DESC', ' DESC', ' ASC'));
  END IF;
  IF p_status IS NOT NULL AND UPPER(p_status) NOT IN ('DRAFT','APPROVED','PUBLISHED') THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Status must be DRAFT, APPROVED or PUBLISHED';
  END IF;

  SET v_where = CONCAT(
    IF(p_term_code    IS NULL, ' AND ? IS NULL', ' AND t.code = ?'),
    IF(p_program_code IS NULL, ' AND ? IS NULL', ' AND pr.code = ?'),
    IF(p_grade        IS NULL, ' AND ? IS NULL', ' AND r.grade = ?'),
    ' AND r.status = ?',
    IF(p_min_total    IS NULL, ' AND ? IS NULL', ' AND r.total_marks >= ?'));
  SET @rb_term = p_term_code, @rb_prog = p_program_code, @rb_grade = p_grade,
      @rb_status = UPPER(COALESCE(p_status, 'PUBLISHED')), @rb_min = p_min_total,
      @rb_limit = COALESCE(p_limit, 100);
  SET @rb_sql = CONCAT(
    'SELECT ', v_select,
    ' FROM result r',
    ' JOIN enrollment e ON e.enrollment_id = r.enrollment_id',
    ' JOIN student st ON st.student_id = e.student_id',
    ' JOIN program pr ON pr.program_id = st.program_id',
    ' JOIN section s ON s.section_id = e.section_id',
    ' JOIN course c ON c.course_id = s.course_id',
    ' JOIN term t ON t.term_id = s.term_id',
    ' WHERE 1 = 1', v_where, v_order, ' LIMIT ?');
  PREPARE rb_stmt FROM @rb_sql;
  EXECUTE rb_stmt USING @rb_term, @rb_prog, @rb_grade, @rb_status, @rb_min, @rb_limit;
  DEALLOCATE PREPARE rb_stmt;
END$$

DELIMITER ;

/* ---------------------------------------------------------------------
   PART 9 : AUDIT VIEW  (empty result = healthy)
   --------------------------------------------------------------------- */
CREATE VIEW vw_enrollment_audit AS
SELECT s.section_id, s.section_code, s.capacity, s.enrolled_count,
       (SELECT COUNT(*) FROM enrollment e WHERE e.section_id = s.section_id AND e.status = 'ENROLLED') AS actual_count
  FROM section s
 WHERE s.enrolled_count <> (SELECT COUNT(*) FROM enrollment e WHERE e.section_id = s.section_id AND e.status = 'ENROLLED')
    OR s.enrolled_count > s.capacity;

/* ---------------------------------------------------------------------
   PART 10 : DEMO DATA + AUTOMATED VERIFICATION
   --------------------------------------------------------------------- */
DELIMITER $$

CREATE PROCEDURE seed_demo_data()
BEGIN
  INSERT INTO program (code, name, min_credits) VALUES ('BTCS','B.Tech Computer Science',20), ('BSDS','B.Sc Data Science',18);

  INSERT INTO student (reg_no, full_name, program_id) VALUES
    ('REG001','Aarav Kumar',1), ('REG002','Divya Lakshmi',1), ('REG003','Karthik Raj',1),
    ('REG004','Meena Iyer',1),  ('REG005','Naveen Babu',2),   ('REG006','Priya Nair',2);

  INSERT INTO course (code, title, credits) VALUES
    ('CS101','Intro to Programming',4), ('CS102','Data Structures',4), ('CS201','Databases',3),
    ('MA101','Calculus',3), ('PH101','Physics',3), ('EN101','Technical English',2), ('SEM000','Seminar (zero credit)',0);
  INSERT INTO prerequisite (course_id, prereq_course_id, min_grade_points) VALUES
    ((SELECT course_id FROM course WHERE code='CS102'), (SELECT course_id FROM course WHERE code='CS101'), 1.00),
    ((SELECT course_id FROM course WHERE code='CS201'), (SELECT course_id FROM course WHERE code='CS102'), 1.00);

  /* grade rule version 1 and a stricter version 2 */
  INSERT INTO grade_version (label, effective_from) VALUES ('Rules 2025 (v1)','2025-06-01'), ('Rules 2026 (v2)','2026-01-01');
  INSERT INTO grade_rule (version_id, grade, min_total, grade_points) VALUES
    (1,'A',85,4.00),(1,'B',70,3.00),(1,'C',55,2.00),(1,'D',40,1.00),(1,'F',0,0.00),
    (2,'A',90,4.00),(2,'B',75,3.00),(2,'C',60,2.00),(2,'D',45,1.00),(2,'F',0,0.00);

  INSERT INTO term (code, start_date, end_date, status, grade_version_id) VALUES
    ('2026-ODD','2026-01-05','2026-05-30','OPEN',1),
    ('2026-EVEN','2026-07-01','2026-11-30','OPEN',2);

  INSERT INTO section (section_code, course_id, term_id, capacity, day_of_week, start_time, end_time) VALUES
    ('T1-CS101-A',(SELECT course_id FROM course WHERE code='CS101'),1, 3,1,'09:00','10:30'),
    ('T1-MA101-A',(SELECT course_id FROM course WHERE code='MA101'),1,10,1,'10:00','11:30'),
    ('T1-PH101-A',(SELECT course_id FROM course WHERE code='PH101'),1,10,2,'09:00','10:30'),
    ('T1-EN101-A',(SELECT course_id FROM course WHERE code='EN101'),1,10,3,'09:00','10:00'),
    ('T1-SEM000-A',(SELECT course_id FROM course WHERE code='SEM000'),1,10,4,'14:00','15:00'),
    ('T2-CS101-A',(SELECT course_id FROM course WHERE code='CS101'),2, 5,5,'09:00','10:30'),
    ('T2-CS102-A',(SELECT course_id FROM course WHERE code='CS102'),2, 2,1,'09:00','10:30'),
    ('T2-CS201-A',(SELECT course_id FROM course WHERE code='CS201'),2, 5,2,'09:00','10:30');

  CALL exam_scheduler_schedule(fn_sec('T1-CS101-A'), '2026-05-10','09:00','12:00','HALL-1');
  CALL exam_scheduler_schedule(fn_sec('T1-PH101-A'), '2026-05-10','11:00','13:00','HALL-2');
  CALL exam_scheduler_schedule(fn_sec('T1-MA101-A'), '2026-05-11','09:00','12:00','HALL-1');
END$$

CREATE PROCEDURE t_log(IN p_name VARCHAR(80), IN p_ok TINYINT, IN p_detail VARCHAR(250))
BEGIN
  INSERT INTO test_result (scenario, outcome, detail) VALUES (p_name, IF(p_ok = 1, 'PASS', 'FAIL'), p_detail);
END$$

CREATE PROCEDURE run_all_verification()
BEGIN
  DECLARE v_err TINYINT DEFAULT 0;
  DECLARE v_msg VARCHAR(250) DEFAULT '';
  DECLARE v_enr INT;
  DECLARE v_loaded INT;
  DECLARE v_rej INT;
  DECLARE v_rows INT;
  DECLARE v_res INT;
  DECLARE v_req INT;
  DECLARE v_req2 INT;
  DECLARE v_pub INT;
  DECLARE v_cnt INT;
  DECLARE v_grade VARCHAR(3);
  DECLARE v_cgpa_before DECIMAL(4,2);
  DECLARE CONTINUE HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_msg = MESSAGE_TEXT;
    SET v_err = 1;
  END;
  DELETE FROM test_result;

  /* ===== REGISTRATION: capacity (final seat), prerequisites, clashes ===== */
  CALL registration_enroll(fn_stu('REG001'), fn_sec('T1-CS101-A'), 0, v_enr);
  CALL registration_enroll(fn_stu('REG002'), fn_sec('T1-CS101-A'), 0, v_enr);
  CALL registration_enroll(fn_stu('REG003'), fn_sec('T1-CS101-A'), 0, v_enr);     -- final seat (3 of 3)
  SET v_err = 0; SET v_msg = '';
  CALL registration_enroll(fn_stu('REG004'), fn_sec('T1-CS101-A'), 0, v_enr);     -- 4th student: full
  CALL t_log('Section capacity cannot be exceeded', v_err = 1 AND v_msg = 'Section capacity exceeded', v_msg);
  CALL t_log('Seat counter matches enrollments (3 of 3)',
             (SELECT enrolled_count FROM section WHERE section_code = 'T1-CS101-A') = 3, NULL);

  SET v_err = 0; SET v_msg = '';
  CALL registration_enroll(fn_stu('REG001'), fn_sec('T1-MA101-A'), 0, v_enr);     -- Mon 10:00 clashes with CS101 Mon 09:00-10:30
  CALL t_log('Timetable clash blocked', v_err = 1 AND v_msg LIKE 'Timetable clash%', v_msg);

  SET v_err = 0; SET v_msg = '';
  CALL registration_enroll(fn_stu('REG001'), fn_sec('T1-PH101-A'), 0, v_enr);     -- exam 05-10 11:00 overlaps CS101 exam 09:00-12:00
  CALL t_log('Student exam-slot overlap blocked at registration', v_err = 1 AND v_msg LIKE 'Exam slots overlap%', v_msg);

  SET v_err = 0; SET v_msg = '';
  CALL registration_enroll(fn_stu('REG001'), fn_sec('T1-CS101-A'), 0, v_enr);
  CALL t_log('Duplicate registration blocked', v_err = 1, v_msg);

  CALL registration_enroll(fn_stu('REG001'), fn_sec('T1-EN101-A'), 0, v_enr);
  CALL registration_enroll(fn_stu('REG002'), fn_sec('T1-EN101-A'), 0, v_enr);
  CALL registration_enroll(fn_stu('REG003'), fn_sec('T1-EN101-A'), 0, v_enr);
  CALL registration_enroll(fn_stu('REG004'), fn_sec('T1-EN101-A'), 0, v_enr);
  CALL registration_enroll(fn_stu('REG001'), fn_sec('T1-SEM000-A'), 0, v_enr);
  CALL registration_enroll(fn_stu('REG004'), fn_sec('T1-MA101-A'), 0, v_enr);
  CALL registration_enroll(fn_stu('REG006'), fn_sec('T1-MA101-A'), 0, v_enr);

  SET v_err = 0; SET v_msg = '';
  CALL registration_enroll(fn_stu('REG002'), fn_sec('T2-CS102-A'), 0, v_enr);     -- needs CS101 first
  CALL t_log('Prerequisite required for CS102', v_err = 1 AND v_msg = 'Prerequisites not met', v_msg);

  /* ===== EXAM SCHEDULER ===== */
  SET v_err = 0; SET v_msg = '';
  CALL exam_scheduler_schedule(fn_sec('T1-EN101-A'), '2026-05-10','10:00','11:00','HALL-3');   -- REG001-3 also sit CS101 09-12
  CALL t_log('Exam scheduling blocked when enrolled students clash', v_err = 1 AND v_msg LIKE 'Exam clash%', v_msg);
  SET v_err = 0; SET v_msg = '';
  CALL exam_scheduler_schedule(fn_sec('T2-CS201-A'), '2026-05-10','10:00','11:00','HALL-1');   -- venue already used by CS101 exam
  CALL t_log('Exam venue double-booking blocked', v_err = 1 AND v_msg LIKE 'Venue already booked%', v_msg);
  SET v_err = 0; SET v_msg = '';
  CALL exam_scheduler_schedule(fn_sec('T1-EN101-A'), '2026-05-12','09:00','11:00','HALL-3');
  CALL t_log('Clash-free exam slot accepted', v_err = 0, v_msg);

  /* ===== MARKS IMPORT: malformed rows are logged, good rows are saved ===== */
  INSERT INTO mark_import_stage (batch_id, line_no, reg_no, section_id, internal_raw, exam_raw) VALUES
    (1,1,'REG001',fn_sec('T1-CS101-A'),'30','55'),
    (1,2,'REG002',fn_sec('T1-CS101-A'),'10','15'),
    (1,3,'REG003',fn_sec('T1-CS101-A'),'25','40'),
    (1,4,'REG999',fn_sec('T1-CS101-A'),'20','30'),     -- unknown student
    (1,5,'REG002',fn_sec('T1-CS101-A'),'12','abc'),    -- malformed number
    (1,6,'',      fn_sec('T1-CS101-A'),'20','30'),     -- missing reg no
    (1,7,'REG003',fn_sec('T1-CS101-A'),'45','10');     -- internal 45 > max 40
  CALL marks_import_process(1, v_loaded, v_rej);
  CALL t_log('Mark import: 3 good rows loaded, 4 bad rows rejected', v_loaded = 3 AND v_rej = 4,
             CONCAT('loaded ', v_loaded, ', rejected ', v_rej));
  CALL t_log('Mark import: rejected rows logged with reasons',
             (SELECT COUNT(*) FROM import_error WHERE batch_id = 1) = 4, NULL);
  CALL t_log('Mark import: bad row did not overwrite earlier good mark',
             (SELECT m.exam_marks FROM mark_entry m JOIN enrollment e ON e.enrollment_id = m.enrollment_id
               WHERE e.student_id = fn_stu('REG002') AND e.section_id = fn_sec('T1-CS101-A')) = 15, NULL);

  INSERT INTO mark_import_stage (batch_id, line_no, reg_no, section_id, internal_raw, exam_raw) VALUES
    (2,1,'REG001',fn_sec('T1-EN101-A'),'35','60'), (2,2,'REG002',fn_sec('T1-EN101-A'),'30','50'),
    (2,3,'REG003',fn_sec('T1-EN101-A'),'20','30'), (2,4,'REG004',fn_sec('T1-EN101-A'),'28','45'),
    (2,5,'REG001',fn_sec('T1-SEM000-A'),'40','60'),
    (2,6,'REG004',fn_sec('T1-MA101-A'),'36','59'), (2,7,'REG006',fn_sec('T1-MA101-A'),'5','10');
  CALL marks_import_process(2, v_loaded, v_rej);
  CALL t_log('Mark import batch 2: 7 loaded, 0 rejected', v_loaded = 7 AND v_rej = 0, CONCAT(v_loaded, '/', v_rej));

  CALL marks_moderate(fn_sec('T1-CS101-A'), 'REG003', 5, 'MODERATOR');            -- 65 -> 70
  SET v_err = 0; SET v_msg = '';
  CALL marks_moderate(fn_sec('T1-CS101-A'), 'REG003', 25, 'MODERATOR');
  CALL t_log('Moderation limited to +/-10 marks', v_err = 1, v_msg);

  /* ===== GRADING RULES: version 1, then a version change before publication ===== */
  CALL gpa_engine_compute_results(1, v_rows);
  SET v_grade = (SELECT r.grade FROM result r JOIN enrollment e ON e.enrollment_id = r.enrollment_id
                  WHERE e.student_id = fn_stu('REG001') AND e.section_id = fn_sec('T1-CS101-A'));
  CALL t_log('Rule v1: 85 marks = grade A', v_rows = 10 AND v_grade = 'A', CONCAT(v_rows, ' results, grade ', v_grade));

  CALL gpa_engine_set_term_version(1, 2);                                          -- switch the term to the stricter rules
  CALL gpa_engine_compute_results(1, v_rows);
  SET v_grade = (SELECT r.grade FROM result r JOIN enrollment e ON e.enrollment_id = r.enrollment_id
                  WHERE e.student_id = fn_stu('REG001') AND e.section_id = fn_sec('T1-CS101-A'));
  CALL t_log('Rule v2 (version change): same 85 marks = grade B', v_grade = 'B', v_grade);
  CALL t_log('Results record the rule version used',
             (SELECT COUNT(*) FROM result WHERE grade_version_id = 2) = 10, NULL);

  /* ===== APPROVAL + PUBLICATION ===== */
  SET v_err = 0; SET v_msg = '';
  CALL result_publish(1);
  CALL t_log('Publish blocked before approval', v_err = 1, v_msg);
  SET v_err = 0; SET v_msg = '';
  UPDATE result SET status = 'PUBLISHED' WHERE result_id = 1;
  CALL t_log('Direct DRAFT -> PUBLISHED jump blocked by trigger', v_err = 1, v_msg);
  CALL result_approve(1, 'REGISTRAR');
  CALL result_publish(1);
  CALL t_log('Approved results published',
             (SELECT COUNT(*) FROM result WHERE status = 'PUBLISHED') = 10, NULL);

  SET v_err = 0; SET v_msg = '';
  UPDATE result SET total_marks = 99 WHERE result_id = 1;
  CALL t_log('Published result immutable: UPDATE blocked', v_err = 1, v_msg);
  SET v_err = 0; SET v_msg = '';
  DELETE FROM result WHERE result_id = 1;
  CALL t_log('Published result immutable: DELETE blocked', v_err = 1, v_msg);
  SET v_err = 0; SET v_msg = '';
  CALL marks_moderate(fn_sec('T1-CS101-A'), 'REG001', 3, 'MODERATOR');
  CALL t_log('Marks frozen after publication', v_err = 1, v_msg);
  SET v_err = 0; SET v_msg = '';
  CALL gpa_engine_set_term_version(1, 1);
  CALL t_log('Grade rules frozen for a published term', v_err = 1, v_msg);
  SET v_err = 0; SET v_msg = '';
  CALL gpa_engine_compute_results(1, v_rows);
  CALL t_log('Recompute skips published rows (no change, no error)',
             v_err = 0 AND v_rows = 0 AND (SELECT COUNT(*) FROM result WHERE grade_version_id = 2) = 10, CONCAT(v_rows, ' rows touched'));

  /* ===== CORRECTION APPROVAL TRAIL ===== */
  SET v_res = (SELECT r.result_id FROM result r JOIN enrollment e ON e.enrollment_id = r.enrollment_id
                WHERE e.student_id = fn_stu('REG003') AND e.section_id = fn_sec('T1-CS101-A'));
  CALL result_correction_request(v_res, 76, 'Re-evaluation of answer script', 'EXAM_CELL', v_req);
  SET v_err = 0; SET v_msg = '';
  CALL result_correction_decide(v_req, 'EXAM_CELL', 1, 'self approval');
  CALL t_log('Requester cannot approve own correction', v_err = 1, v_msg);
  CALL result_correction_decide(v_req, 'CONTROLLER', 1, 'Verified with re-evaluation sheet');
  CALL t_log('Approved correction applied under the result''s own rule version',
             (SELECT total_marks FROM result WHERE result_id = v_res) = 76
             AND (SELECT grade FROM result WHERE result_id = v_res) = 'B'
             AND (SELECT grade_version_id FROM result WHERE result_id = v_res) = 2, NULL);
  CALL result_correction_request(v_res, 100, 'Student appeal for full marks', 'EXAM_CELL', v_req2);
  CALL result_correction_decide(v_req2, 'CONTROLLER', 0, 'No evidence');
  CALL t_log('Rejected correction leaves result unchanged',
             (SELECT total_marks FROM result WHERE result_id = v_res) = 76, NULL);
  CALL t_log('Correction audit trail complete (2 requests, 1 applied, 1 rejected)',
             (SELECT COUNT(*) FROM result_audit WHERE result_id = v_res AND action = 'CORRECTION_REQUESTED') = 2
             AND (SELECT COUNT(*) FROM result_audit WHERE result_id = v_res AND action = 'CORRECTION_APPLIED') = 1
             AND (SELECT COUNT(*) FROM result_audit WHERE result_id = v_res AND action = 'CORRECTION_REJECTED') = 1, NULL);
  SET v_err = 0; SET v_msg = '';
  UPDATE result SET total_marks = 50 WHERE result_id = v_res;
  CALL t_log('Direct edit still blocked after a correction (flag reset)', v_err = 1, v_msg);

  /* ===== GPA EDGE CASES + PROGRESSION ===== */
  CALL t_log('GPA REG001 = 3.33 (zero-credit course ignored)', fn_term_gpa(fn_stu('REG001'), 1) = 3.33,
             CAST(fn_term_gpa(fn_stu('REG001'), 1) AS CHAR));
  CALL t_log('GPA with no results is NULL (no divide-by-zero)', fn_term_gpa(fn_stu('REG005'), 1) IS NULL, NULL);
  CALL t_log('GPA when every course failed is 0.00', fn_term_gpa(fn_stu('REG006'), 1) = 0.00, NULL);
  CALL t_log('GPA REG003 = 2.33 after correction', fn_term_gpa(fn_stu('REG003'), 1) = 2.33,
             CAST(fn_term_gpa(fn_stu('REG003'), 1) AS CHAR));
  CALL t_log('Credits earned REG001 = 6 (zero-credit adds nothing)', fn_credits_earned(fn_stu('REG001')) = 6, NULL);

  CALL gpa_engine_decide_progression(1, v_rows);
  CALL t_log('Progression: REG001 PROMOTED',
             (SELECT decision FROM progression WHERE student_id = fn_stu('REG001') AND term_id = 1) = 'PROMOTED', NULL);
  CALL t_log('Progression: REG002 PROBATION (CGPA 1.00)',
             (SELECT decision FROM progression WHERE student_id = fn_stu('REG002') AND term_id = 1) = 'PROBATION', NULL);
  CALL t_log('Progression: REG006 DETAINED (CGPA 0.00)',
             (SELECT decision FROM progression WHERE student_id = fn_stu('REG006') AND term_id = 1) = 'DETAINED', NULL);
  CALL t_log('Progression: student without results not decided',
             NOT EXISTS (SELECT 1 FROM progression WHERE student_id = fn_stu('REG005')), NULL);

  /* ===== TERM 2: prerequisites after publication, repeat course, scheduler publication ===== */
  SET v_err = 0; SET v_msg = '';
  CALL registration_enroll(fn_stu('REG002'), fn_sec('T2-CS102-A'), 0, v_enr);     -- REG002 failed CS101
  CALL t_log('Failed prerequisite still blocks CS102', v_err = 1 AND v_msg = 'Prerequisites not met', v_msg);
  SET v_err = 0; SET v_msg = '';
  CALL registration_enroll(fn_stu('REG001'), fn_sec('T2-CS102-A'), 0, v_enr);     -- REG001 passed CS101 (B)
  CALL t_log('Passed prerequisite allows CS102', v_err = 0 AND v_enr IS NOT NULL, v_msg);

  SET v_cgpa_before = fn_cgpa(fn_stu('REG002'));
  CALL registration_enroll(fn_stu('REG002'), fn_sec('T2-CS101-A'), 0, v_enr);     -- REG002 repeats CS101
  INSERT INTO mark_import_stage (batch_id, line_no, reg_no, section_id, internal_raw, exam_raw)
  VALUES (3,1,'REG002',fn_sec('T2-CS101-A'),'30','50');
  CALL marks_import_process(3, v_loaded, v_rej);
  CALL gpa_engine_compute_results(2, v_rows);
  CALL result_approve(2, 'REGISTRAR');
  UPDATE term SET result_publish_at = NOW() - INTERVAL 1 MINUTE WHERE term_id = 2;
  CALL result_publish_due(v_pub);                                                  -- what the scheduler event runs
  CALL t_log('Scheduler publishes approved term when due', v_pub >= 1 AND
             (SELECT COUNT(*) FROM result r JOIN enrollment e ON e.enrollment_id = r.enrollment_id
                JOIN section s ON s.section_id = e.section_id WHERE s.term_id = 2 AND r.status = 'PUBLISHED') = 1,
             CONCAT('terms published ', v_pub));
  CALL t_log('Repeat course: CGPA uses best attempt (1.00 -> 3.00)',
             v_cgpa_before = 1.00 AND fn_cgpa(fn_stu('REG002')) = 3.00,
             CONCAT(v_cgpa_before, ' -> ', fn_cgpa(fn_stu('REG002'))));
  CALL t_log('Prerequisite satisfied after the repeat is published', fn_prereqs_missing(fn_stu('REG002'),
             (SELECT course_id FROM course WHERE code = 'CS102')) = 0, NULL);

  /* ===== TRANSCRIPT, REPORT BUILDER, INTEGRITY ===== */
  CALL t_log('Transcript lists 3 published courses for REG001',
             (SELECT COUNT(*) FROM vw_transcript_lines WHERE student_id = fn_stu('REG001')) = 3, fn_transcript(fn_stu('REG001')));
  CALL t_log('fn_transcript shows CGPA', fn_transcript(fn_stu('REG001')) LIKE '%CGPA 3.33%', fn_transcript(fn_stu('REG001')));
  SET v_err = 0; SET v_msg = '';
  CALL report_builder_run('reg_no; DROP TABLE student', NULL, NULL, NULL, NULL, NULL, NULL, NULL, 10);
  CALL t_log('Report builder rejects non-allow-listed column', v_err = 1 AND v_msg LIKE 'Column is not in the allow-list%', v_msg);
  SET v_err = 0; SET v_msg = '';
  CALL report_builder_run('reg_no', NULL, NULL, NULL, NULL, NULL, 'grade; DROP TABLE student', 'ASC', 10);
  CALL t_log('Report builder rejects non-allow-listed ORDER BY', v_err = 1, v_msg);
  SET v_cnt = (SELECT COUNT(*) FROM vw_enrollment_audit);
  CALL t_log('Seat counters match enrollments for every section', v_cnt = 0, CONCAT(v_cnt, ' mismatches'));
END$$

DELIMITER ;

/* =====================================================================
   RUN SECTION  (everything below executes automatically)
   ===================================================================== */
CALL seed_demo_data();
CALL run_all_verification();

/* ---- RESULT: test report (all rows should say PASS) ---- */
SELECT test_no, scenario, outcome, detail FROM test_result ORDER BY test_no;

/* ---- RESULT: transcript of REG001 (rows, then summary) ---- */
CALL transcript_generate(fn_stu('REG001'));

/* ---- RESULT: dynamic allow-listed report: term 2026-ODD, best marks first ---- */
CALL report_builder_run('reg_no,student_name,course_code,total_marks,grade,grade_points', '2026-ODD', NULL, NULL, 'PUBLISHED', NULL, 'total_marks', 'DESC', 20);

/* ---- RESULT: progression decisions ---- */
SELECT st.reg_no, st.full_name, p.term_gpa, p.cgpa, p.credits_earned, p.decision
  FROM progression p JOIN student st ON st.student_id = p.student_id ORDER BY st.reg_no;

/* ---- RESULT: rejected rows of the malformed mark file ---- */
SELECT batch_id, line_no, raw_line, error_msg FROM import_error ORDER BY batch_id, line_no;

/* ---- RESULT: result status and correction approval trail ---- */
SELECT audit_id, result_id, action, old_total, new_total, old_grade, new_grade, actor, approver, reason
  FROM result_audit WHERE action LIKE 'CORRECTION%' ORDER BY audit_id;

/* =====================================================================
   OPTIONAL MANUAL TESTS
   =====================================================================
   A) CONCURRENT FINAL SEAT (two Workbench tabs, USE university_engine; in both)
      Free one seat first:  T2-CS102-A has capacity 2, REG001 holds 1 seat.
      Tab 1:  CALL registration_enroll(fn_stu('REG003'), fn_sec('T2-CS102-A'), 15, @e);
              -- takes the 2nd seat, holds the lock for 15 s before commit
      Tab 2 (within 15 s):
              CALL registration_enroll(fn_stu('REG004'), fn_sec('T2-CS102-A'), 0, @e);
              -- waits for tab 1, then fails cleanly: "Section capacity exceeded"
      Check:  SELECT * FROM vw_enrollment_audit;   -- must stay empty

   B) TURN ON THE RESULT-PUBLICATION SCHEDULER
      SET GLOBAL event_scheduler = ON;
      ALTER EVENT ev_result_publication ENABLE;

   C) SECURITY NOTE
      Published-result immutability is enforced by triggers. In production,
      REVOKE UPDATE/DELETE on result from application users and GRANT only
      EXECUTE on the procedures, so nobody can set @correction_ctx themselves.
   ===================================================================== */
