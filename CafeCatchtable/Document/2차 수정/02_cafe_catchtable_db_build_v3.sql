/*
===============================================================================
카페 캐치테이블 - DB 구축 스크립트 (3차 수정)

생성 대상:
  - 기존 데이터 정리 (좌석 상태 'Available' → '빈자리', 마감 '24:00' → '23:59')
  - SEAT 상태 CHECK 제약조건 1개
  - 예약 조회 인덱스 1개
  - 직접 DML 차단용 보조 패키지 1개
  - 저장 프로시저 10개
  - 트리거 5개
  - 노쇼·자동 퇴실 DBMS_SCHEDULER 작업 1개

2차 대비 변경:
  1) TRG_RESV_VALIDATE  : 적정인원·사용중지 검사는 INSERT 때만 (UPDATE 때 재검사로
                          취소·퇴실·노쇼 처리가 막히던 문제 수정)
  2) TRG_RESV_SEAT_SYNC : 체크인 → '이용중', 퇴실 → '빈자리'만 변경.
                          취소·노쇼는 좌석을 바꾸지 않고, '사용중지' 좌석은 건드리지 않음
  3) SP_GET_AVAILABLE_SLOTS : 1시간 슬롯 → 30분 슬롯 (FR-11)
  4) SP_CREATE_RESERVATION  : 입실 정각·30분, 체류 30분 단위·최대 4시간 검사 (FR-12)
  5) SP_EXPIRE_NOSHOW       : 퇴실예정이 지난 '이용중' 예약 자동 '이용완료' 추가 (FR-18)
  6) 기존 데이터 정리 단계 추가, 다시 실행해도 "이미 존재" 오류가 나지 않도록 처리

실행 계정:
  CAFE_CATCHTABLE
  (스케줄러 작업 생성에 CREATE JOB 권한 필요 — 관리자 계정에서
   GRANT CREATE JOB TO CAFE_CATCHTABLE; 실행)

실행 방법:
  SQL Developer 에서 CAFE_CATCHTABLE 로 접속 → 전체 선택 → F5 (스크립트 실행)
===============================================================================
*/

--------------------------------------------------------------------------------
-- 0. 기존 데이터 정리 (CHECK 제약조건을 넣기 전에 먼저 실행해야 합니다)
--------------------------------------------------------------------------------

-- 지난 학기 데이터의 'Available' 등 허용 값이 아닌 좌석 상태를 '빈자리'로 통일
UPDATE SEAT
   SET STATUS = '빈자리'
 WHERE STATUS NOT IN ('빈자리', '이용중', '사용중지')
    OR STATUS IS NULL;

-- 좌석 상태 기본값도 '빈자리'로 변경
ALTER TABLE SEAT MODIFY (STATUS DEFAULT '빈자리');

-- 'HH24:MI' 로 변환할 수 없는 24:00 마감은 23:59 로 본다 (보고서 제약사항)
UPDATE CAFE SET END_TIME   = '23:59' WHERE END_TIME   = '24:00';
UPDATE CAFE SET START_TIME = '00:00' WHERE START_TIME = '24:00';

COMMIT;

--------------------------------------------------------------------------------
-- 1. SEAT 상태 CHECK 제약조건 및 예약 조회 인덱스
--------------------------------------------------------------------------------

-- 좌석 상태는 '빈자리', '이용중', '사용중지' 세 값만 허용합니다.
-- ('예약됨'은 저장하지 않고, 조회 시각에 걸친 '예약완료' 예약이 있으면 화면에서 표시)
BEGIN
    EXECUTE IMMEDIATE
        'ALTER TABLE SEAT ADD CONSTRAINT CK_SEAT_STATUS ' ||
        'CHECK (STATUS IN (''빈자리'', ''이용중'', ''사용중지''))';
EXCEPTION
    WHEN OTHERS THEN
        IF SQLCODE <> -2264 THEN   -- ORA-02264: 이미 같은 이름의 제약조건 존재
            RAISE;
        END IF;
END;
/

-- 예약 조회 인덱스 (NFR-04)
BEGIN
    EXECUTE IMMEDIATE
        'CREATE INDEX IDX_RESV_SEAT_START ON RESERVATION (SEAT_ID, START_DT)';
EXCEPTION
    WHEN OTHERS THEN
        -- ORA-00955: 같은 이름 존재 / ORA-01408: 같은 컬럼 인덱스 이미 존재
        IF SQLCODE NOT IN (-955, -1408) THEN
            RAISE;
        END IF;
END;
/

--------------------------------------------------------------------------------
-- 2. 예약 테이블의 직접 DML 차단을 위한 내부 보조 패키지
--    저장 프로시저에서만 G_ALLOWED를 TRUE로 설정합니다.
--    (같은 세션에서 직접 TRUE로 바꿀 수 있으므로 "실수 방지" 수준의 차단입니다.
--     테스트 데이터를 넣을 때는 아래처럼 감싸서 INSERT 합니다.
--       BEGIN PKG_RESV_DML.G_ALLOWED := TRUE;
--         INSERT INTO RESERVATION ...;
--       PKG_RESV_DML.G_ALLOWED := FALSE; COMMIT; END;
--       / )
--------------------------------------------------------------------------------

CREATE OR REPLACE PACKAGE PKG_RESV_DML AS
    G_ALLOWED BOOLEAN := FALSE;
END PKG_RESV_DML;
/

--------------------------------------------------------------------------------
-- 3. 저장 프로시저 10개
--------------------------------------------------------------------------------

-- 3-1. 예약 생성
-- IN : p_member_id, p_seat_id, p_start_dt, p_end_dt, p_visitor_count
-- OUT: p_reservation_id, p_result_code (성공 0)
CREATE OR REPLACE PROCEDURE SP_CREATE_RESERVATION (
    p_member_id      IN  MEMBER.MEMBER_ID%TYPE,
    p_seat_id        IN  SEAT.SEAT_ID%TYPE,
    p_start_dt       IN  DATE,
    p_end_dt         IN  DATE,
    p_visitor_count  IN  NUMBER,
    p_reservation_id OUT RESERVATION.RESERVATION_ID%TYPE,
    p_result_code    OUT NUMBER
) AS
    v_locked_seat    SEAT.SEAT_ID%TYPE;
    v_member_check   MEMBER.MEMBER_ID%TYPE;
    v_capacity       SEAT.CAPACITY%TYPE;
    v_seat_status    SEAT.STATUS%TYPE;
    v_cafe_id        CAFE.CAFE_ID%TYPE;
    v_start_time     CAFE.START_TIME%TYPE;
    v_end_time       CAFE.END_TIME%TYPE;
    v_operating_days CAFE.OPERATING_DAYS%TYPE;
    v_day_code       VARCHAR2(3);
    v_open_dt        DATE;
    v_close_dt       DATE;
    v_stay_min       NUMBER;
    v_count          NUMBER;
BEGIN
    p_reservation_id := NULL;
    p_result_code := 0;

    -- 시작/종료 시각의 기본 유효성
    IF p_start_dt IS NULL OR p_end_dt IS NULL OR p_end_dt <= p_start_dt THEN
        p_result_code := -20001;
        ROLLBACK;
        RETURN;
    END IF;

    -- 같은 좌석을 대상으로 한 동시 예약 요청을 직렬화
    SELECT SEAT_ID
      INTO v_locked_seat
      FROM SEAT
     WHERE SEAT_ID = p_seat_id
       FOR UPDATE;

    SELECT S.CAPACITY, S.STATUS, Z.CAFE_ID,
           C.START_TIME, C.END_TIME, C.OPERATING_DAYS
      INTO v_capacity, v_seat_status, v_cafe_id,
           v_start_time, v_end_time, v_operating_days
      FROM SEAT S
      JOIN ZONE Z ON Z.ZONE_ID = S.ZONE_ID
      JOIN CAFE C ON C.CAFE_ID = Z.CAFE_ID
     WHERE S.SEAT_ID = p_seat_id;

    -- 한 회원이 다른 좌석에 동시에 예약하는 경우도 검사할 수 있도록 회원 행 잠금
    SELECT MEMBER_ID
      INTO v_member_check
      FROM MEMBER
     WHERE MEMBER_ID = p_member_id
       FOR UPDATE;

    IF v_seat_status = '사용중지' THEN
        p_result_code := -20009;
        ROLLBACK;
        RETURN;
    END IF;

    -- 현재 이후부터 7일 이내
    IF p_start_dt <= SYSDATE OR p_start_dt > SYSDATE + 7 THEN
        p_result_code := -20002;
        ROLLBACK;
        RETURN;
    END IF;

    -- 좌석 적정인원 확인
    IF p_visitor_count IS NULL OR p_visitor_count < 1
       OR p_visitor_count > v_capacity THEN
        p_result_code := -20003;
        ROLLBACK;
        RETURN;
    END IF;

    -- 영업 요일 확인
    -- OPERATING_DAYS는 'MON,TUE,WED,THU,FRI,SAT,SUN' 형식 (대소문자 무관)
    v_day_code := UPPER(TO_CHAR(p_start_dt, 'DY', 'NLS_DATE_LANGUAGE=ENGLISH'));
    IF INSTR(',' || REPLACE(UPPER(v_operating_days), ' ', '') || ',',
             ',' || v_day_code || ',') = 0 THEN
        p_result_code := -20001;
        ROLLBACK;
        RETURN;
    END IF;

    -- 영업 시작/종료 시각 확인. 자정을 넘기는 영업은 지원하지 않습니다.
    v_open_dt := TRUNC(p_start_dt)
                 + (TO_DATE(v_start_time, 'HH24:MI')
                    - TRUNC(TO_DATE(v_start_time, 'HH24:MI')));
    v_close_dt := TRUNC(p_start_dt)
                  + (TO_DATE(v_end_time, 'HH24:MI')
                     - TRUNC(TO_DATE(v_end_time, 'HH24:MI')));

    IF p_start_dt < v_open_dt OR p_end_dt > v_close_dt THEN
        p_result_code := -20001;
        ROLLBACK;
        RETURN;
    END IF;

    -- 예약 시간 규칙 (FR-12)
    -- 입실은 정각 또는 30분, 체류시간은 30분 단위로 30분 ~ 4시간
    -- (위반도 -20001 "영업시간 안에서만 예약할 수 있습니다" 로 처리)
    v_stay_min := ROUND((p_end_dt - p_start_dt) * 1440);
    IF TO_CHAR(p_start_dt, 'MI') NOT IN ('00', '30')
       OR TO_CHAR(p_start_dt, 'SS') <> '00'
       OR MOD(v_stay_min, 30) <> 0
       OR v_stay_min > 240 THEN
        p_result_code := -20001;
        ROLLBACK;
        RETURN;
    END IF;

    -- 같은 좌석의 유효 예약 시간 중복 확인 (끝 = 다음 시작은 허용)
    SELECT COUNT(*)
      INTO v_count
      FROM RESERVATION R
     WHERE R.SEAT_ID = p_seat_id
       AND R.STATUS IN ('예약완료', '이용중')
       AND p_start_dt < R.END_DT
       AND p_end_dt > R.START_DT;

    IF v_count > 0 THEN
        p_result_code := -20004;
        ROLLBACK;
        RETURN;
    END IF;

    -- 같은 회원의 다른 예약과 시간 중복 확인
    SELECT COUNT(*)
      INTO v_count
      FROM RESERVATION R
     WHERE R.MEMBER_ID = p_member_id
       AND R.STATUS IN ('예약완료', '이용중')
       AND p_start_dt < R.END_DT
       AND p_end_dt > R.START_DT;

    IF v_count > 0 THEN
        p_result_code := -20005;
        ROLLBACK;
        RETURN;
    END IF;

    PKG_RESV_DML.G_ALLOWED := TRUE;

    INSERT INTO RESERVATION (
        MEMBER_ID, SEAT_ID, START_DT, END_DT,
        VISITOR_COUNT, STATUS, CREATED_AT
    ) VALUES (
        p_member_id, p_seat_id, p_start_dt, p_end_dt,
        p_visitor_count, '예약완료', SYSDATE
    ) RETURNING RESERVATION_ID INTO p_reservation_id;

    PKG_RESV_DML.G_ALLOWED := FALSE;
    COMMIT;

EXCEPTION
    WHEN NO_DATA_FOUND THEN
        PKG_RESV_DML.G_ALLOWED := FALSE;
        ROLLBACK;
        p_result_code := -20007;
    WHEN OTHERS THEN
        PKG_RESV_DML.G_ALLOWED := FALSE;
        ROLLBACK;
        IF SQLCODE BETWEEN -20010 AND -20001 THEN
            p_result_code := SQLCODE;
        ELSE
            p_result_code := -20007;
        END IF;
END;
/

-- 3-2. 예약 취소: 본인 예약이고 '예약완료'이며 입실 전인 경우만 취소
CREATE OR REPLACE PROCEDURE SP_CANCEL_RESERVATION (
    p_reservation_id IN RESERVATION.RESERVATION_ID%TYPE,
    p_member_id      IN MEMBER.MEMBER_ID%TYPE,
    p_result_code    OUT NUMBER
) AS
    v_member_id RESERVATION.MEMBER_ID%TYPE;
    v_status    RESERVATION.STATUS%TYPE;
    v_start_dt  RESERVATION.START_DT%TYPE;
BEGIN
    p_result_code := 0;

    SELECT MEMBER_ID, STATUS, START_DT
      INTO v_member_id, v_status, v_start_dt
      FROM RESERVATION
     WHERE RESERVATION_ID = p_reservation_id
       FOR UPDATE;

    IF v_member_id <> p_member_id THEN
        p_result_code := -20008;
        ROLLBACK;
        RETURN;
    END IF;

    IF v_status <> '예약완료' OR SYSDATE >= v_start_dt THEN
        p_result_code := -20007;
        ROLLBACK;
        RETURN;
    END IF;

    PKG_RESV_DML.G_ALLOWED := TRUE;
    UPDATE RESERVATION
       SET STATUS = '예약취소'
     WHERE RESERVATION_ID = p_reservation_id;
    PKG_RESV_DML.G_ALLOWED := FALSE;

    COMMIT;
EXCEPTION
    WHEN NO_DATA_FOUND THEN
        PKG_RESV_DML.G_ALLOWED := FALSE;
        ROLLBACK;
        p_result_code := -20007;
    WHEN OTHERS THEN
        PKG_RESV_DML.G_ALLOWED := FALSE;
        ROLLBACK;
        IF SQLCODE BETWEEN -20010 AND -20001 THEN
            p_result_code := SQLCODE;
        ELSE
            p_result_code := -20007;
        END IF;
END;
/

-- 3-3. 체크인: 입실예정 10분 전부터 15분 후까지
CREATE OR REPLACE PROCEDURE SP_CHECK_IN (
    p_reservation_id IN RESERVATION.RESERVATION_ID%TYPE,
    p_member_id      IN MEMBER.MEMBER_ID%TYPE,
    p_result_code    OUT NUMBER
) AS
    v_member_id RESERVATION.MEMBER_ID%TYPE;
    v_start_dt  RESERVATION.START_DT%TYPE;
    v_status    RESERVATION.STATUS%TYPE;
BEGIN
    p_result_code := 0;

    SELECT MEMBER_ID, START_DT, STATUS
      INTO v_member_id, v_start_dt, v_status
      FROM RESERVATION
     WHERE RESERVATION_ID = p_reservation_id
       FOR UPDATE;

    IF v_member_id <> p_member_id THEN
        p_result_code := -20008;
        ROLLBACK;
        RETURN;
    END IF;

    IF v_status <> '예약완료' THEN
        p_result_code := -20007;
        ROLLBACK;
        RETURN;
    END IF;

    IF SYSDATE < v_start_dt - (10 / 1440)
       OR SYSDATE > v_start_dt + (15 / 1440) THEN
        p_result_code := -20006;
        ROLLBACK;
        RETURN;
    END IF;

    PKG_RESV_DML.G_ALLOWED := TRUE;
    UPDATE RESERVATION
       SET ACTUAL_IN = SYSDATE,
           STATUS = '이용중'
     WHERE RESERVATION_ID = p_reservation_id;
    PKG_RESV_DML.G_ALLOWED := FALSE;

    COMMIT;
EXCEPTION
    WHEN NO_DATA_FOUND THEN
        PKG_RESV_DML.G_ALLOWED := FALSE;
        ROLLBACK;
        p_result_code := -20007;
    WHEN OTHERS THEN
        PKG_RESV_DML.G_ALLOWED := FALSE;
        ROLLBACK;
        IF SQLCODE BETWEEN -20010 AND -20001 THEN
            p_result_code := SQLCODE;
        ELSE
            p_result_code := -20007;
        END IF;
END;
/

-- 3-4. 퇴실: ACTUAL_OUT 기록 및 '이용완료' 변경
CREATE OR REPLACE PROCEDURE SP_CHECK_OUT (
    p_reservation_id IN RESERVATION.RESERVATION_ID%TYPE,
    p_member_id      IN MEMBER.MEMBER_ID%TYPE,
    p_result_code    OUT NUMBER
) AS
    v_member_id RESERVATION.MEMBER_ID%TYPE;
    v_status    RESERVATION.STATUS%TYPE;
BEGIN
    p_result_code := 0;

    SELECT MEMBER_ID, STATUS
      INTO v_member_id, v_status
      FROM RESERVATION
     WHERE RESERVATION_ID = p_reservation_id
       FOR UPDATE;

    IF v_member_id <> p_member_id THEN
        p_result_code := -20008;
        ROLLBACK;
        RETURN;
    END IF;

    IF v_status <> '이용중' THEN
        p_result_code := -20007;
        ROLLBACK;
        RETURN;
    END IF;

    PKG_RESV_DML.G_ALLOWED := TRUE;
    UPDATE RESERVATION
       SET ACTUAL_OUT = SYSDATE,
           STATUS = '이용완료'
     WHERE RESERVATION_ID = p_reservation_id;
    PKG_RESV_DML.G_ALLOWED := FALSE;

    COMMIT;
EXCEPTION
    WHEN NO_DATA_FOUND THEN
        PKG_RESV_DML.G_ALLOWED := FALSE;
        ROLLBACK;
        p_result_code := -20007;
    WHEN OTHERS THEN
        PKG_RESV_DML.G_ALLOWED := FALSE;
        ROLLBACK;
        IF SQLCODE BETWEEN -20010 AND -20001 THEN
            p_result_code := SQLCODE;
        ELSE
            p_result_code := -20007;
        END IF;
END;
/

-- 3-5. 노쇼·자동 퇴실 처리 (DBMS_SCHEDULER 가 5분마다 실행, Java 에서 호출하지 않음)
--   ① 입실예정 + 15분이 지났고 아직 '예약완료'인 예약 → '노쇼'
--   ② 퇴실예정이 지났는데 아직 '이용중'인 예약 → '이용완료' (ACTUAL_OUT = 퇴실예정)
--      → TRG_RESV_SEAT_SYNC 가 좌석을 '빈자리'로 변경
CREATE OR REPLACE PROCEDURE SP_EXPIRE_NOSHOW AS
BEGIN
    PKG_RESV_DML.G_ALLOWED := TRUE;

    UPDATE RESERVATION
       SET STATUS = '노쇼'
     WHERE STATUS = '예약완료'
       AND START_DT + (15 / 1440) < SYSDATE;

    UPDATE RESERVATION
       SET STATUS     = '이용완료',
           ACTUAL_OUT = END_DT
     WHERE STATUS = '이용중'
       AND END_DT < SYSDATE;

    PKG_RESV_DML.G_ALLOWED := FALSE;
    COMMIT;
EXCEPTION
    WHEN OTHERS THEN
        PKG_RESV_DML.G_ALLOWED := FALSE;
        ROLLBACK;
        RAISE;
END;
/

-- 3-6. 카페의 좌석별 30분 예약 가능 슬롯 조회 (FR-11)
-- 반환: SEAT_ID, SEAT_NUM, ZONE_NAME, SLOT_START, AVAILABLE(Y/N)
-- 휴무일이면 빈 커서를 반환합니다 (앱이 "영업일이 아닙니다" 안내).
CREATE OR REPLACE PROCEDURE SP_GET_AVAILABLE_SLOTS (
    p_cafe_id       IN CAFE.CAFE_ID%TYPE,
    p_date          IN DATE,
    p_visitor_count IN NUMBER,
    p_cursor        OUT SYS_REFCURSOR
) AS
    v_start_time CAFE.START_TIME%TYPE;
    v_end_time   CAFE.END_TIME%TYPE;
    v_days       CAFE.OPERATING_DAYS%TYPE;
    v_day_code   VARCHAR2(3);
    v_open_dt    DATE;
    v_close_dt   DATE;
BEGIN
    SELECT START_TIME, END_TIME, OPERATING_DAYS
      INTO v_start_time, v_end_time, v_days
      FROM CAFE
     WHERE CAFE_ID = p_cafe_id;

    v_day_code := UPPER(TO_CHAR(p_date, 'DY', 'NLS_DATE_LANGUAGE=ENGLISH'));

    IF INSTR(',' || REPLACE(UPPER(v_days), ' ', '') || ',',
             ',' || v_day_code || ',') = 0 THEN
        OPEN p_cursor FOR
            SELECT CAST(NULL AS NUMBER)       AS SEAT_ID,
                   CAST(NULL AS VARCHAR2(20)) AS SEAT_NUM,
                   CAST(NULL AS VARCHAR2(50)) AS ZONE_NAME,
                   CAST(NULL AS DATE)         AS SLOT_START,
                   CAST(NULL AS VARCHAR2(1))  AS AVAILABLE
              FROM DUAL
             WHERE 1 = 0;
        RETURN;
    END IF;

    v_open_dt := TRUNC(p_date)
                 + (TO_DATE(v_start_time, 'HH24:MI')
                    - TRUNC(TO_DATE(v_start_time, 'HH24:MI')));
    v_close_dt := TRUNC(p_date)
                  + (TO_DATE(v_end_time, 'HH24:MI')
                     - TRUNC(TO_DATE(v_end_time, 'HH24:MI')));

    OPEN p_cursor FOR
        SELECT S.SEAT_ID,
               S.SEAT_NUM,
               Z.ZONE_NAME,
               SLOT_DATA.SLOT_START,
               CASE
                   WHEN S.CAPACITY < p_visitor_count THEN 'N'
                   WHEN EXISTS (
                       SELECT 1
                         FROM RESERVATION R
                        WHERE R.SEAT_ID = S.SEAT_ID
                          AND R.STATUS IN ('예약완료', '이용중')
                          AND SLOT_DATA.SLOT_START < R.END_DT
                          AND SLOT_DATA.SLOT_START + (1 / 48) > R.START_DT
                   ) THEN 'N'
                   ELSE 'Y'
               END AS AVAILABLE
          FROM SEAT S
          JOIN ZONE Z ON Z.ZONE_ID = S.ZONE_ID
          CROSS JOIN (
              -- 영업 시작부터 30분 간격, 마감 전에 끝나는 슬롯만
              SELECT v_open_dt + (LEVEL - 1) / 48 AS SLOT_START
                FROM DUAL
              CONNECT BY LEVEL <= FLOOR((v_close_dt - v_open_dt) * 48)
          ) SLOT_DATA
         WHERE Z.CAFE_ID = p_cafe_id
           AND S.STATUS <> '사용중지'
           AND SLOT_DATA.SLOT_START > SYSDATE
         ORDER BY Z.ZONE_NAME, S.SEAT_NUM, SLOT_DATA.SLOT_START;
END;
/

-- 3-7. 구역별 통계 조회 (p_to 미포함)
-- 반환: ZONE_NAME, RESV_COUNT, AVG_STAY_MIN, OCCUPANCY_RATE(%),
--       TURNOVER, NOSHOW_RATE(%)
CREATE OR REPLACE PROCEDURE SP_ZONE_STATS (
    p_cafe_id IN CAFE.CAFE_ID%TYPE,
    p_from    IN DATE,
    p_to      IN DATE,
    p_cursor  OUT SYS_REFCURSOR
) AS
BEGIN
    IF p_from IS NULL OR p_to IS NULL OR p_to <= p_from THEN
        OPEN p_cursor FOR
            SELECT CAST(NULL AS VARCHAR2(50)) AS ZONE_NAME,
                   CAST(NULL AS NUMBER) AS RESV_COUNT,
                   CAST(NULL AS NUMBER) AS AVG_STAY_MIN,
                   CAST(NULL AS NUMBER) AS OCCUPANCY_RATE,
                   CAST(NULL AS NUMBER) AS TURNOVER,
                   CAST(NULL AS NUMBER) AS NOSHOW_RATE
              FROM DUAL
             WHERE 1 = 0;
        RETURN;
    END IF;

    OPEN p_cursor FOR
        WITH CAFE_INFO AS (
            SELECT START_TIME, END_TIME, OPERATING_DAYS
              FROM CAFE
             WHERE CAFE_ID = p_cafe_id
        ),
        CALENDAR_DAYS AS (
            SELECT TRUNC(p_from) + LEVEL - 1 AS WORK_DATE
              FROM DUAL
            CONNECT BY LEVEL <= TRUNC(p_to) - TRUNC(p_from) + 1
        ),
        OPEN_HOURS AS (
            SELECT NVL(SUM(
                       GREATEST(
                           0,
                           (LEAST(
                                D.WORK_DATE + (TO_DATE(CI.END_TIME, 'HH24:MI')
                                - TRUNC(TO_DATE(CI.END_TIME, 'HH24:MI'))),
                                p_to
                            ) - GREATEST(
                                D.WORK_DATE + (TO_DATE(CI.START_TIME, 'HH24:MI')
                                - TRUNC(TO_DATE(CI.START_TIME, 'HH24:MI'))),
                                p_from
                            )) * 24
                       )
                   ), 0) AS TOTAL_OPEN_HOURS
              FROM CALENDAR_DAYS D
              CROSS JOIN CAFE_INFO CI
             WHERE INSTR(',' || REPLACE(UPPER(CI.OPERATING_DAYS), ' ', '') || ',',
                         ',' || UPPER(TO_CHAR(D.WORK_DATE, 'DY',
                                               'NLS_DATE_LANGUAGE=ENGLISH')) || ',') > 0
        ),
        ZONE_SEATS AS (
            SELECT Z.ZONE_ID,
                   Z.ZONE_NAME,
                   COUNT(S.SEAT_ID) AS SEAT_COUNT
              FROM ZONE Z
              LEFT JOIN SEAT S ON S.ZONE_ID = Z.ZONE_ID
             WHERE Z.CAFE_ID = p_cafe_id
             GROUP BY Z.ZONE_ID, Z.ZONE_NAME
        ),
        RESV AS (
            SELECT S.ZONE_ID,
                   COUNT(*) AS RESV_COUNT,
                   AVG(CASE WHEN R.STATUS = '이용완료'
                            THEN (R.ACTUAL_OUT - R.ACTUAL_IN) * 1440
                       END) AS AVG_STAY_MIN,
                   SUM(CASE WHEN R.STATUS IN ('예약완료', '이용중', '이용완료')
                            THEN GREATEST(0,
                                 (LEAST(R.END_DT, p_to)
                                  - GREATEST(R.START_DT, p_from)) * 24)
                            ELSE 0
                       END) AS RESERVED_HOURS,
                   SUM(CASE WHEN R.STATUS = '이용완료' THEN 1 ELSE 0 END)
                       AS COMPLETED_COUNT,
                   SUM(CASE WHEN R.STATUS = '노쇼' THEN 1 ELSE 0 END)
                       AS NOSHOW_COUNT
              FROM RESERVATION R
              JOIN SEAT S ON S.SEAT_ID = R.SEAT_ID
              JOIN ZONE Z ON Z.ZONE_ID = S.ZONE_ID
             WHERE Z.CAFE_ID = p_cafe_id
               AND R.START_DT < p_to
               AND R.END_DT > p_from
             GROUP BY S.ZONE_ID
        )
        SELECT ZS.ZONE_NAME,
               NVL(R.RESV_COUNT, 0) AS RESV_COUNT,
               ROUND(R.AVG_STAY_MIN, 1) AS AVG_STAY_MIN,
               ROUND(
                   CASE
                       WHEN ZS.SEAT_COUNT = 0 OR OH.TOTAL_OPEN_HOURS = 0 THEN 0
                       ELSE NVL(R.RESERVED_HOURS, 0)
                            / (ZS.SEAT_COUNT * OH.TOTAL_OPEN_HOURS) * 100
                   END, 2
               ) AS OCCUPANCY_RATE,
               ROUND(NVL(R.COMPLETED_COUNT, 0)
                     / NULLIF(ZS.SEAT_COUNT, 0), 2) AS TURNOVER,
               ROUND(NVL(R.NOSHOW_COUNT, 0)
                     / NULLIF(NVL(R.RESV_COUNT, 0), 0) * 100, 2) AS NOSHOW_RATE
          FROM ZONE_SEATS ZS
          CROSS JOIN OPEN_HOURS OH
          LEFT JOIN RESV R ON R.ZONE_ID = ZS.ZONE_ID
         ORDER BY ZS.ZONE_NAME;
END;
/

-- 3-8. 일일 예약 타임라인 (O-10)
CREATE OR REPLACE PROCEDURE SP_OWNER_DAILY_RESERVATIONS (
    p_cafe_id IN  CAFE.CAFE_ID%TYPE,
    p_date    IN  DATE,
    p_cursor  OUT SYS_REFCURSOR
) AS
    v_day_start DATE := TRUNC(p_date);
BEGIN
    OPEN p_cursor FOR
        SELECT r.RESERVATION_ID, r.SEAT_ID, s.SEAT_NUM, z.ZONE_NAME,
               r.MEMBER_ID, m.NAME AS MEMBER_NAME, m.PHONE,
               r.START_DT, r.END_DT, r.VISITOR_COUNT, r.STATUS,
               r.ACTUAL_IN, r.ACTUAL_OUT, r.CREATED_AT
          FROM RESERVATION r
          JOIN SEAT   s ON s.SEAT_ID   = r.SEAT_ID
          JOIN ZONE   z ON z.ZONE_ID   = s.ZONE_ID
          JOIN MEMBER m ON m.MEMBER_ID = r.MEMBER_ID
         WHERE z.CAFE_ID  = p_cafe_id
           AND r.START_DT < v_day_start + 1     -- 그날 24:00 전에 시작하고
           AND r.END_DT   > v_day_start         -- 그날 00:00 후에 끝나는 예약
         ORDER BY z.ZONE_NAME, s.SEAT_NUM, r.START_DT;
END;
/

-- 3-9. 예약자 상세 (+ 점주 ID) (O-11)
CREATE OR REPLACE PROCEDURE SP_OWNER_RESERVATION_DETAIL (
    p_reservation_id IN  RESERVATION.RESERVATION_ID%TYPE,
    p_cursor         OUT SYS_REFCURSOR
) AS
BEGIN
    OPEN p_cursor FOR
        SELECT r.RESERVATION_ID, r.SEAT_ID, s.SEAT_NUM, z.ZONE_NAME,
               r.MEMBER_ID, m.NAME AS MEMBER_NAME, m.PHONE,
               r.START_DT, r.END_DT, r.VISITOR_COUNT, r.STATUS,
               r.ACTUAL_IN, r.ACTUAL_OUT, r.CREATED_AT,
               c.OWNER_ID
          FROM RESERVATION r
          JOIN SEAT   s ON s.SEAT_ID   = r.SEAT_ID
          JOIN ZONE   z ON z.ZONE_ID   = s.ZONE_ID
          JOIN CAFE   c ON c.CAFE_ID   = z.CAFE_ID
          JOIN MEMBER m ON m.MEMBER_ID = r.MEMBER_ID
         WHERE r.RESERVATION_ID = p_reservation_id;
END;
/

-- 3-10. 인기 좌석 TOP 3 (p_to 미포함) (O-12)
CREATE OR REPLACE PROCEDURE SP_POPULAR_SEATS (
    p_cafe_id IN  CAFE.CAFE_ID%TYPE,
    p_from    IN  DATE,
    p_to      IN  DATE,
    p_cursor  OUT SYS_REFCURSOR
) AS
BEGIN
    OPEN p_cursor FOR
        SELECT SEAT_ID, SEAT_NUM, ZONE_NAME, RESV_COUNT
          FROM (
                SELECT s.SEAT_ID, s.SEAT_NUM, z.ZONE_NAME, COUNT(*) AS RESV_COUNT
                  FROM RESERVATION r
                  JOIN SEAT s ON s.SEAT_ID = r.SEAT_ID
                  JOIN ZONE z ON z.ZONE_ID = s.ZONE_ID
                 WHERE z.CAFE_ID   = p_cafe_id
                   AND r.START_DT >= p_from
                   AND r.START_DT <  p_to
                   AND r.STATUS   <> '예약취소'
                 GROUP BY s.SEAT_ID, s.SEAT_NUM, z.ZONE_NAME
                 ORDER BY RESV_COUNT DESC, s.SEAT_NUM
               )
         WHERE ROWNUM <= 3;
END;
/

--------------------------------------------------------------------------------
-- 4. 트리거 5개
--------------------------------------------------------------------------------

-- 4-1. 예약 INSERT/UPDATE 검증 및 프로시저를 통하지 않은 직접 DML 차단
--   - 직접 DML 차단, 퇴실 > 입실 검사는 INSERT·UPDATE 모두
--   - 적정인원·사용중지 검사는 INSERT(새 예약) 때만
--     (UPDATE 때도 검사하면 점주가 좌석을 '사용중지'로 바꾸거나 적정인원을 줄였을 때
--      기존 예약의 취소·체크인·퇴실·노쇼 처리가 모두 막힘)
CREATE OR REPLACE TRIGGER TRG_RESV_VALIDATE
BEFORE INSERT OR UPDATE ON RESERVATION
FOR EACH ROW
DECLARE
    v_capacity    SEAT.CAPACITY%TYPE;
    v_seat_status SEAT.STATUS%TYPE;
BEGIN
    IF NOT PKG_RESV_DML.G_ALLOWED THEN
        RAISE_APPLICATION_ERROR(
            -20007,
            '예약은 지정된 저장프로시저로 처리해야 합니다'
        );
    END IF;

    IF :NEW.END_DT <= :NEW.START_DT THEN
        RAISE_APPLICATION_ERROR(-20001, '영업시간 안에서만 예약할 수 있습니다');
    END IF;

    IF INSERTING THEN
        SELECT CAPACITY, STATUS
          INTO v_capacity, v_seat_status
          FROM SEAT
         WHERE SEAT_ID = :NEW.SEAT_ID;

        IF :NEW.VISITOR_COUNT IS NULL OR :NEW.VISITOR_COUNT < 1
           OR :NEW.VISITOR_COUNT > v_capacity THEN
            RAISE_APPLICATION_ERROR(-20003, '이 좌석의 적정인원을 넘었습니다');
        END IF;

        IF v_seat_status = '사용중지' THEN
            RAISE_APPLICATION_ERROR(-20009, '현재 운영하지 않는 좌석입니다');
        END IF;
    END IF;
END;
/

-- 4-2. 예약 상태 변경에 따른 좌석 상태 동기화
--   - 체크인('이용중'으로 바뀜)   → 좌석 '이용중'
--   - 퇴실('이용중' → '이용완료') → 좌석 '빈자리'
--   - 취소·노쇼는 좌석 상태를 바꾸지 않음
--     (좌석 하나에 예약이 여러 건이라, 다른 사람이 이용 중인 좌석이 '빈자리'로 바뀌는 것 방지)
--   - '사용중지' 좌석은 바꾸지 않음
CREATE OR REPLACE TRIGGER TRG_RESV_SEAT_SYNC
AFTER UPDATE OF STATUS ON RESERVATION
FOR EACH ROW
BEGIN
    IF :NEW.STATUS = '이용중' AND :OLD.STATUS <> '이용중' THEN
        UPDATE SEAT
           SET STATUS = '이용중'
         WHERE SEAT_ID = :NEW.SEAT_ID
           AND STATUS <> '사용중지';
    ELSIF :OLD.STATUS = '이용중' AND :NEW.STATUS = '이용완료' THEN
        UPDATE SEAT
           SET STATUS = '빈자리'
         WHERE SEAT_ID = :NEW.SEAT_ID
           AND STATUS = '이용중';
    END IF;
END;
/

-- 4-3. 예약 생성/수정/삭제 이력 기록
CREATE OR REPLACE TRIGGER TRG_RESV_HISTORY
AFTER INSERT OR UPDATE OR DELETE ON RESERVATION
FOR EACH ROW
BEGIN
    IF INSERTING THEN
        INSERT INTO RESERVATION_LOG (
            RESERVATION_ID, ACTION, OLD_STATUS, NEW_STATUS, CHANGED_AT
        ) VALUES (
            :NEW.RESERVATION_ID, 'INSERT', NULL, :NEW.STATUS, SYSDATE
        );
    ELSIF UPDATING THEN
        INSERT INTO RESERVATION_LOG (
            RESERVATION_ID, ACTION, OLD_STATUS, NEW_STATUS, CHANGED_AT
        ) VALUES (
            :NEW.RESERVATION_ID, 'UPDATE', :OLD.STATUS, :NEW.STATUS, SYSDATE
        );
    ELSIF DELETING THEN
        INSERT INTO RESERVATION_LOG (
            RESERVATION_ID, ACTION, OLD_STATUS, NEW_STATUS, CHANGED_AT
        ) VALUES (
            :OLD.RESERVATION_ID, 'DELETE', :OLD.STATUS, NULL, SYSDATE
        );
    END IF;
END;
/

-- 4-4. 미래 유효 예약이 남아 있는 좌석 삭제 방지 (복합 트리거)
-- 1) BEFORE STATEMENT에서 예약이 유효한 좌석 ID를 미리 수집합니다.
-- 2) BEFORE EACH ROW에서는 RESERVATION을 다시 조회하지 않고 수집값만 확인합니다.
-- 따라서 FK_RESV_SEAT의 ON DELETE CASCADE와 함께 실행되어도
-- 행 단위 트리거의 mutating table(ORA-04091) 오류를 피할 수 있습니다.
CREATE OR REPLACE TRIGGER TRG_SEAT_DELETE_GUARD
FOR DELETE ON SEAT
COMPOUND TRIGGER
    TYPE t_active_seat_ids IS TABLE OF BOOLEAN INDEX BY VARCHAR2(100);
    g_active_seat_ids t_active_seat_ids;

    BEFORE STATEMENT IS
    BEGIN
        -- 현재 이후 종료 시각이 남아 있고 예약완료/이용중인 좌석을 미리 수집합니다.
        FOR r IN (
            SELECT DISTINCT SEAT_ID
              FROM RESERVATION
             WHERE STATUS IN ('예약완료', '이용중')
               AND END_DT > SYSDATE
        ) LOOP
            g_active_seat_ids(TO_CHAR(r.SEAT_ID)) := TRUE;
        END LOOP;
    END BEFORE STATEMENT;

    BEFORE EACH ROW IS
    BEGIN
        IF g_active_seat_ids.EXISTS(TO_CHAR(:OLD.SEAT_ID)) THEN
            RAISE_APPLICATION_ERROR(-20010, '예약이 남아 있는 좌석입니다');
        END IF;
    END BEFORE EACH ROW;
END TRG_SEAT_DELETE_GUARD;
/

-- 4-5. OWNER 등록 시 해당 회원의 ROLE을 OWNER로 변경
CREATE OR REPLACE TRIGGER TRG_OWNER_ROLE
AFTER INSERT ON OWNER
FOR EACH ROW
BEGIN
    UPDATE MEMBER
       SET ROLE = 'OWNER'
     WHERE MEMBER_ID = :NEW.OWNER_ID;
END;
/

--------------------------------------------------------------------------------
-- 5. 노쇼·자동 퇴실 스케줄러: 5분 간격 실행
--    다시 실행할 때를 위해 기존 작업이 있으면 지우고 새로 만듭니다.
--------------------------------------------------------------------------------

BEGIN
    DBMS_SCHEDULER.DROP_JOB(JOB_NAME => 'JOB_EXPIRE_NOSHOW', FORCE => TRUE);
EXCEPTION
    WHEN OTHERS THEN
        IF SQLCODE <> -27475 THEN   -- ORA-27475: 작업이 없음 (처음 실행)
            RAISE;
        END IF;
END;
/

BEGIN
    DBMS_SCHEDULER.CREATE_JOB(
        JOB_NAME        => 'JOB_EXPIRE_NOSHOW',
        JOB_TYPE        => 'STORED_PROCEDURE',
        JOB_ACTION      => 'SP_EXPIRE_NOSHOW',
        START_DATE      => SYSTIMESTAMP,
        REPEAT_INTERVAL => 'FREQ=MINUTELY;INTERVAL=5',
        ENABLED         => TRUE,
        COMMENTS        => '5분마다 노쇼 처리 및 퇴실예정이 지난 이용중 예약 자동 퇴실'
    );
END;
/

--------------------------------------------------------------------------------
-- 6. 생성 결과 및 컴파일 오류 확인
--------------------------------------------------------------------------------

-- 모든 객체의 STATUS 가 VALID 여야 합니다 (테이블·인덱스·작업 포함 25줄)
SELECT OBJECT_TYPE, OBJECT_NAME, STATUS
  FROM USER_OBJECTS
 WHERE OBJECT_NAME IN (
    'MEMBER', 'OWNER', 'CAFE', 'ZONE', 'SEAT', 'RESERVATION', 'RESERVATION_LOG',
    'IDX_RESV_SEAT_START',
    'PKG_RESV_DML',
    'SP_CREATE_RESERVATION', 'SP_CANCEL_RESERVATION', 'SP_CHECK_IN',
    'SP_CHECK_OUT', 'SP_EXPIRE_NOSHOW', 'SP_GET_AVAILABLE_SLOTS', 'SP_ZONE_STATS',
    'SP_OWNER_DAILY_RESERVATIONS', 'SP_OWNER_RESERVATION_DETAIL', 'SP_POPULAR_SEATS',
    'TRG_RESV_VALIDATE', 'TRG_RESV_SEAT_SYNC', 'TRG_RESV_HISTORY',
    'TRG_SEAT_DELETE_GUARD', 'TRG_OWNER_ROLE', 'JOB_EXPIRE_NOSHOW'
 )
 ORDER BY OBJECT_TYPE, OBJECT_NAME;

-- SEAT 상태 CHECK 제약조건 생성 및 활성화 확인 (STATUS = ENABLED)
SELECT CONSTRAINT_NAME, CONSTRAINT_TYPE, STATUS
  FROM USER_CONSTRAINTS
 WHERE TABLE_NAME = 'SEAT'
   AND CONSTRAINT_NAME = 'CK_SEAT_STATUS';

-- 스케줄러 작업 확인 (ENABLED = TRUE, STATE = SCHEDULED)
SELECT JOB_NAME, ENABLED, STATE, REPEAT_INTERVAL
  FROM USER_SCHEDULER_JOBS
 WHERE JOB_NAME = 'JOB_EXPIRE_NOSHOW';

-- 컴파일 오류 (결과가 0건이어야 합니다)
SELECT NAME, TYPE, LINE, POSITION, TEXT
  FROM USER_ERRORS
 ORDER BY NAME, SEQUENCE;

/*
문서의 오류 코드:
  -20001 영업일·영업시간 밖 (입실 정각·30분, 체류 30분 단위·최대 4시간 위반 포함)
  -20002 과거 또는 7일 초과
  -20003 인원 > 적정인원
  -20004 좌석 시간 중복
  -20005 회원의 동시간 예약 존재
  -20006 체크인 허용 시간 밖
  -20007 현재 상태에서 불가한 동작 (프로시저를 거치지 않은 직접 DML 포함)
  -20008 본인 예약 아님
  -20009 사용중지 좌석
  -20010 예약 남은 좌석 삭제

프로시저 성공 결과 코드는 0입니다.
SP_EXPIRE_NOSHOW 는 스케줄러가 실행하므로, Java 가 호출하는 프로시저는 9개입니다.
*/
