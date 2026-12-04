# Project 07 - University Examination, Results & Academic Progression Engine

Single-file MySQL project: `university_exam_engine.sql`
Database created by the script: `university_engine`

## Requirements
- MySQL Server **8.0.19 or later** (window functions, `CHECK` constraints, generated columns)
- MySQL Workbench (any recent version)

## Connect and run (MySQL Workbench)
1. Open Workbench. Under **MySQL Connections** click your local connection
   (or **+** to create one: host `127.0.0.1`, port `3306`, user `root`) and enter the password.
2. **Edit > Preferences > SQL Editor**: untick **Safe Updates**, then reconnect.
3. **File > Open SQL Script** and choose `university_exam_engine.sql`.
4. Press **Ctrl+Shift+Enter** (lightning bolt) to run the whole file. It takes only a few seconds.
5. Read the result tabs at the bottom.

The script starts with `DROP DATABASE IF EXISTS university_engine`, so re-running is safe and resets everything.

## What you should see
| Result tab | Meaning |
|---|---|
| Test report | Every row should say **PASS** (49 scenarios) |
| Transcript of REG001 | Published courses with running term GPA, then a summary line |
| Dynamic report | Allow-listed columns, filtered and sorted with bind variables |
| Progression decisions | PROMOTED / PROBATION / DETAINED per student |
| Rejected mark rows | The malformed rows of the mark file, with reasons |
| Correction trail | Request, approval and rejection history of a published result |

## Modules (Oracle package -> MySQL)
| Oracle requirement | MySQL implementation |
|---|---|
| PKG_REGISTRATION | `registration_enroll`, `registration_drop`, `fn_prereqs_missing` |
| PKG_EXAM_SCHEDULER | `exam_scheduler_schedule` (student clash and venue clash checks) |
| PKG_MARKS_IMPORT | `marks_import_process` (per-row error handling), `marks_moderate` |
| PKG_GPA_ENGINE | `gpa_engine_compute_results`, `gpa_engine_set_term_version`, `gpa_engine_decide_progression`, `fn_term_gpa`, `fn_cgpa`, `fn_credits_earned` |
| FN_TRANSCRIPT | `fn_transcript`, `transcript_generate`, `vw_transcript_lines` |
| FORALL SAVE EXCEPTIONS | Row loop where each row has its own `EXIT HANDLER`: bad rows go to `import_error`, good rows are saved |
| Collections for imports | Staging table `mark_import_stage` |
| Compound triggers | `trg_enr_bi` (capacity, timetable clash, exam overlap), `trg_mark_*`, `trg_result_*` |
| Scheduler for publication | `EVENT ev_result_publication` (created disabled), `result_publish_due` |
| Dynamic report builder | `report_builder_run` with the `report_column_allowlist` table |

## Business rules enforced
- Prerequisites must be passed (published result, not F, minimum grade points).
- Section capacity cannot be exceeded (seat is locked, so concurrent final-seat requests are serialised).
- A student's classes and exam slots cannot overlap.
- Grades follow **versioned** grading rules; each result stores the rule version it used.
- Results go DRAFT -> APPROVED -> PUBLISHED; published results and their marks are immutable.
- A published result changes only through an audited correction: request, then a **different** person decides.

## Scenarios verified by the test report
Final-seat capacity, timetable clash, exam overlap, malformed mark-file rows (4 bad rows rejected, 3 good rows saved),
grade-rule version change (same 85 marks: A under v1, B under v2), correction approval trail,
and GPA edge cases (no results = NULL, all fail = 0.00, zero-credit course ignored, repeat course uses best attempt).

## Manual tests
**Concurrent final seat (two Workbench tabs, run `USE university_engine;` in both)**
- Tab 1: `CALL registration_enroll(fn_stu('REG003'), fn_sec('T2-CS102-A'), 15, @e);`
  (takes the last seat and holds the lock for 15 s)
- Tab 2 (within 15 s): `CALL registration_enroll(fn_stu('REG002'), fn_sec('T2-CS102-A'), 0, @e);`
  It waits, then fails with `Section capacity exceeded`.
- Check: `SELECT * FROM vw_enrollment_audit;` returns 0 rows.

**Enable the scheduler**
```sql
SET GLOBAL event_scheduler = ON;
ALTER EVENT ev_result_publication ENABLE;
```

**Try your own report**
```sql
CALL report_builder_run('reg_no,course_code,grade', '2026-ODD', NULL, 'B', 'PUBLISHED', NULL, 'reg_no', 'ASC', 50);
```
Allowed columns: reg_no, student_name, program, course_code, course_title, credits, term, section,
total_marks, grade, grade_points, result_status, grade_version. Anything else is rejected.

## Security note
Immutability is enforced by triggers. In a real deployment, `REVOKE UPDATE, DELETE ON result` from application users
and grant only `EXECUTE` on the procedures, so nobody can set the correction flag themselves.

## Troubleshooting
| Problem | Fix |
|---|---|
| `Error 1175` safe update mode | Untick Safe Updates in Preferences and reconnect |
| `Error 1418` creating a function | Not expected here; if seen, run `SET GLOBAL log_bin_trust_function_creators = 1;` as an admin |
| Window function syntax error | MySQL is older than 8.0; upgrade |
| `Access denied` on `DROP DATABASE` | Connect with a user that has CREATE / DROP privileges (for example `root`) |
