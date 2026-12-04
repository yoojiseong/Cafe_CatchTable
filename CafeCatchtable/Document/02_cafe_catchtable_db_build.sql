/*
===============================================================================
카페 캐치테이블 - DB 구축 스크립트 (통합본: 프로시저 2개, 트리거 2개)

교수님 피드백 "많은 수의 저장프로시저·트리거를 복합 기능을 가진 1, 2개로 줄일 것" 반영.
기존 프로시저 10개 + 트리거 5개를 아래로 합쳤습니다.

  종류       이름                     하는 일
  ---------  -----------------------  ----------------------------------------------
  프로시저   SP_RESERVE               예약 생성: 잠금 → 검사 7단계 → INSERT → (트리거) 이력 → COMMIT
  프로시저   SP_RESERVATION_STATUS    상태 전이: 취소·체크인·퇴실(단건), 노쇼·자동 퇴실(커서 루프 일괄)
                                      → (트리거) 좌석 상태 동기화 + 이력
  트리거     TRG_RESERVATION          RESERVATION 복합 트리거: 검증 + 좌석 상태 동기화 + 이력
  트리거     TRG_SEAT                 SEAT 복합 트리거: 예약 남은 좌석 삭제 방지 + 이용중 좌석 상태 보호
  패키지     PKG_RESV_DML             직접 DML 차단 플래그 (보조)
  작업       JOB_EXPIRE_NOSHOW        5분마다 SP_RESERVATION_STATUS('EXPIRE') 실행

  옛 객체와의 대응
  ---------------------------------------------  ------------------------------------------
  지금                                           옛 객체
  SP_RESERVE                                     SP_CREATE_RESERVATION, COMMAND('CREATE')
  SP_RESERVATION_STATUS('CANCEL')                SP_CANCEL_RESERVATION, COMMAND('CANCEL')
  SP_RESERVATION_STATUS('CHECK_IN')              SP_CHECK_IN, COMMAND('CHECK_IN')
  SP_RESERVATION_STATUS('CHECK_OUT')             SP_CHECK_OUT, COMMAND('CHECK_OUT')
  SP_RESERVATION_STATUS('EXPIRE')                SP_EXPIRE_NOSHOW, COMMAND('EXPIRE')
  Java JPA 트랜잭션 (OWNER save + ROLE 변경)     TRG_OWNER_ROLE, COMMAND('OWNER_REGISTER')
  Java PreparedStatement 조회 5종                SP_GET_AVAILABLE_SLOTS, SP_ZONE_STATS,
    (SLOTS, ZONE_STATS, OWNER_DAILY,             SP_OWNER_DAILY_RESERVATIONS,
     OWNER_DETAIL, POPULAR_SEATS)                SP_OWNER_RESERVATION_DETAIL, SP_POPULAR_SEATS,
                                                 SP_CATCHTABLE_QUERY
  조회 SQL 원문: src/main/java/academic/cafecatchtable/jdbc/*Query.java

함께 반영한 v3 수정사항 (2차 검토 결과)
  3-0) 기존 데이터 정리: 좌석 상태 'Available' 등 → '빈자리', 마감 '24:00' → '23:59',
       CK_SEAT_STATUS 를 '빈자리','이용중','사용중지' 세 값으로
  3-1) 적정인원·사용중지 검사는 INSERT 때만 (UPDATE 때 재검사로 취소·퇴실·노쇼가 막히던 문제)
  3-2) 좌석 상태는 체크인 → '이용중', 퇴실 → '빈자리' 만. 취소·노쇼는 좌석을 바꾸지 않고
       '사용중지' 좌석은 건드리지 않음
  3-3) SLOTS: 1시간 → 30분 슬롯
  3-4) CREATE: 입실 정각·30분(초 00), 체류 30분 단위·최대 4시간 (위반 -20001)
  3-5) EXPIRE: 퇴실예정이 지난 '이용중' 예약 자동 '이용완료' (ACTUAL_OUT = END_DT)

실행 계정:
  CAFE_CATCHTABLE
  (스케줄러 작업 생성에 CREATE JOB 권한 필요 — 관리자 계정에서
   GRANT CREATE JOB TO CAFE_CATCHTABLE; 실행)

실행 방법:
  SQL Developer 에서 CAFE_CATCHTABLE 로 접속 → 전체 선택 → F5 (스크립트 실행)
  이미 구축된 DB 에서 다시 실행해도 됩니다 (옛 객체는 지우고, "이미 존재" 오류는 무시).
===============================================================================
*/

--------------------------------------------------------------------------------
-- 0-1. 옛 프로시저·트리거 정리 (없으면 건너뜀)
--------------------------------------------------------------------------------

BEGIN
    FOR o IN (SELECT OBJECT_TYPE, OBJECT_NAME
                FROM USER_OBJECTS
               WHERE (OBJECT_TYPE = 'PROCEDURE' AND OBJECT_NAME IN (
                        'SP_CREATE_RESERVATION', 'SP_CANCEL_RESERVATION', 'SP_CHECK_IN', 'SP_CHECK_OUT',
                        'SP_EXPIRE_NOSHOW', 'SP_GET_AVAILABLE_SLOTS', 'SP_ZONE_STATS',
                        'SP_OWNER_DAILY_RESERVATIONS', 'SP_OWNER_RESERVATION_DETAIL', 'SP_POPULAR_SEATS',
                        'SP_CATCHTABLE_COMMAND', 'SP_CATCHTABLE_QUERY'))
                  OR (OBJECT_TYPE = 'TRIGGER' AND OBJECT_NAME IN (
                        'TRG_RESV_VALIDATE', 'TRG_RESV_SEAT_SYNC', 'TRG_RESV_HISTORY', 'TRG_OWNER_ROLE',
                        'TRG_SEAT_DELETE_GUARD')))
    LOOP
        EXECUTE IMMEDIATE 'DROP ' || o.OBJECT_TYPE || ' ' || o.OBJECT_NAME;
    END LOOP;
END;
/

--------------------------------------------------------------------------------
-- 0-2. 기존 데이터 정리 (CHECK 제약조건을 넣기 전에 먼저 실행해야 합니다)
--------------------------------------------------------------------------------

-- 지난 학기 데이터의 'Available' 등 허용 값이 아닌 좌석 상태를 '빈자리'로 통일
UPDATE SEAT
   SET STATUS = '빈자리'
 WHERE STATUS NOT IN ('빈자리', '이용중', '사용중지')
    OR STATUS IS NULL;

-- 좌석 상태 기본값도 '빈자리'로 변경
ALTER TABLE SEAT MODIFY (STATUS DEFAULT '빈자리');

-- 'HH24:MI' 로 변환할 수 없는 24:00 은 23:59 / 00:00 으로 본다 (보고서 제약사항)
UPDATE CAFE SET END_TIME   = '23:59' WHERE END_TIME   = '24:00';
UPDATE CAFE SET START_TIME = '00:00' WHERE START_TIME = '24:00';

COMMIT;

--------------------------------------------------------------------------------
-- 1. SEAT 상태 CHECK 제약조건 및 예약 조회 인덱스
--------------------------------------------------------------------------------

-- 좌석 상태는 '빈자리', '이용중', '사용중지' 세 값만 허용합니다.
-- ('예약됨'은 저장하지 않고, 조회 시각에 걸친 '예약완료' 예약이 있으면 화면에서 표시)
-- 01 스크립트의 옛 제약('예약됨' 포함)이 남아 있을 수 있으므로 지우고 다시 만듭니다.
BEGIN
    EXECUTE IMMEDIATE 'ALTER TABLE SEAT DROP CONSTRAINT CK_SEAT_STATUS';
EXCEPTION
    WHEN OTHERS THEN
        IF SQLCODE <> -2443 THEN   -- ORA-02443: 제약조건 없음 (처음 실행)
            RAISE;
        END IF;
END;
/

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
--    SP_RESERVE, SP_RESERVATION_STATUS 에서만 G_ALLOWED 를 TRUE 로 설정합니다.
--    (같은 세션에서 직접 TRUE 로 바꿀 수 있으므로 "실수 방지" 수준의 차단입니다.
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
-- 3. 저장 프로시저 2개 (복합·연쇄 기능만 프로시저로 둡니다)
--    단순 조회 5종(시간대·통계·점주 예약 목록/상세·인기 좌석)은 Java 의 PreparedStatement 로,
--    점주 등록은 JPA 트랜잭션으로 옮겼습니다.
--------------------------------------------------------------------------------

-- 3-1. SP_RESERVE : 예약 생성 (FR-12 ~ FR-14)
--   한 번 호출로 일어나는 일
--     ① 좌석·회원 행을 FOR UPDATE 로 잠가 동시 요청을 줄 세움
--     ② 검사 7단계 (IF): 사용중지 → 7일 이내 → 적정인원 → 영업요일 → 영업시간
--                        → 입실 정각·30분/체류 30분 단위·최대 4시간 → 좌석 시간 중복 → 회원 시간 중복
--     ③ RESERVATION INSERT
--     ④ [연쇄] TRG_RESERVATION 이 적정인원·사용중지를 한 번 더 확인하고 RESERVATION_LOG 에 'INSERT' 이력
--     ⑤ COMMIT. 검사·트리거 어디서든 걸리면 ROLLBACK 후 오류 코드 반환
--   OUT p_reservation_id : 성공 시 새 예약번호, 실패 시 NULL
--   OUT p_result_code    : 성공 0, 실패 -20001 ~ -20009
CREATE OR REPLACE PROCEDURE SP_RESERVE (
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
    v_start_time     CAFE.START_TIME%TYPE;
    v_end_time       CAFE.END_TIME%TYPE;
    v_operating_days CAFE.OPERATING_DAYS%TYPE;
    v_day_code       VARCHAR2(3);
    v_open_dt        DATE;
    v_close_dt       DATE;
    v_stay_min       NUMBER;
    v_count          NUMBER;

    /* 검사 실패: 결과 코드를 남기고 되돌린다 */
    PROCEDURE fail(p_code IN NUMBER) IS
    BEGIN
        p_result_code := p_code;
        p_reservation_id := NULL;
        PKG_RESV_DML.G_ALLOWED := FALSE;
        ROLLBACK;
    END fail;
BEGIN
    p_reservation_id := NULL;
    p_result_code := 0;

    -- 시작/종료 시각의 기본 유효성
    IF p_start_dt IS NULL OR p_end_dt IS NULL OR p_end_dt <= p_start_dt THEN
        fail(-20001); RETURN;
    END IF;

    -- ① 같은 좌석을 대상으로 한 동시 예약 요청을 직렬화
    SELECT SEAT_ID INTO v_locked_seat
      FROM SEAT
     WHERE SEAT_ID = p_seat_id
       FOR UPDATE;

    SELECT S.CAPACITY, S.STATUS, C.START_TIME, C.END_TIME, C.OPERATING_DAYS
      INTO v_capacity, v_seat_status, v_start_time, v_end_time, v_operating_days
      FROM SEAT S
      JOIN ZONE Z ON Z.ZONE_ID = S.ZONE_ID
      JOIN CAFE C ON C.CAFE_ID = Z.CAFE_ID
     WHERE S.SEAT_ID = p_seat_id;

    -- 한 회원이 다른 좌석에 동시에 예약하는 경우도 검사할 수 있도록 회원 행 잠금
    SELECT MEMBER_ID INTO v_member_check
      FROM MEMBER
     WHERE MEMBER_ID = p_member_id
       FOR UPDATE;

    -- ② 검사
    IF v_seat_status = '사용중지' THEN
        fail(-20009); RETURN;
    END IF;

    -- 현재 이후부터 7일 이내
    IF p_start_dt <= SYSDATE OR p_start_dt > SYSDATE + 7 THEN
        fail(-20002); RETURN;
    END IF;

    -- 좌석 적정인원
    IF p_visitor_count IS NULL OR p_visitor_count < 1 OR p_visitor_count > v_capacity THEN
        fail(-20003); RETURN;
    END IF;

    -- 영업 요일 (OPERATING_DAYS 는 'MON,TUE,...' 형식, 대소문자 무관)
    v_day_code := UPPER(TO_CHAR(p_start_dt, 'DY', 'NLS_DATE_LANGUAGE=ENGLISH'));
    IF INSTR(',' || REPLACE(UPPER(v_operating_days), ' ', '') || ',',
             ',' || v_day_code || ',') = 0 THEN
        fail(-20001); RETURN;
    END IF;

    -- 영업 시작/종료 시각. 자정을 넘기는 영업은 지원하지 않습니다.
    v_open_dt  := TRUNC(p_start_dt)
                  + (TO_DATE(v_start_time, 'HH24:MI') - TRUNC(TO_DATE(v_start_time, 'HH24:MI')));
    v_close_dt := TRUNC(p_start_dt)
                  + (TO_DATE(v_end_time, 'HH24:MI') - TRUNC(TO_DATE(v_end_time, 'HH24:MI')));
    IF p_start_dt < v_open_dt OR p_end_dt > v_close_dt THEN
        fail(-20001); RETURN;
    END IF;

    -- 예약 시간 규칙: 입실은 정각 또는 30분(초 00), 체류는 30분 단위로 최대 4시간
    v_stay_min := ROUND((p_end_dt - p_start_dt) * 1440);
    IF TO_CHAR(p_start_dt, 'MI') NOT IN ('00', '30')
       OR TO_CHAR(p_start_dt, 'SS') <> '00'
       OR MOD(v_stay_min, 30) <> 0
       OR v_stay_min > 240 THEN
        fail(-20001); RETURN;
    END IF;

    -- 같은 좌석의 유효 예약 시간 중복 (끝 = 다음 시작은 허용)
    SELECT COUNT(*) INTO v_count
      FROM RESERVATION R
     WHERE R.SEAT_ID = p_seat_id
       AND R.STATUS IN ('예약완료', '이용중')
       AND p_start_dt < R.END_DT
       AND p_end_dt   > R.START_DT;
    IF v_count > 0 THEN
        fail(-20004); RETURN;
    END IF;

    -- 같은 회원의 다른 예약과 시간 중복
    SELECT COUNT(*) INTO v_count
      FROM RESERVATION R
     WHERE R.MEMBER_ID = p_member_id
       AND R.STATUS IN ('예약완료', '이용중')
       AND p_start_dt < R.END_DT
       AND p_end_dt   > R.START_DT;
    IF v_count > 0 THEN
        fail(-20005); RETURN;
    END IF;

    -- ③ INSERT → ④ TRG_RESERVATION 이 이력 기록
    PKG_RESV_DML.G_ALLOWED := TRUE;
    INSERT INTO RESERVATION (
        MEMBER_ID, SEAT_ID, START_DT, END_DT, VISITOR_COUNT, STATUS, CREATED_AT
    ) VALUES (
        p_member_id, p_seat_id, p_start_dt, p_end_dt, p_visitor_count, '예약완료', SYSDATE
    ) RETURNING RESERVATION_ID INTO p_reservation_id;
    PKG_RESV_DML.G_ALLOWED := FALSE;

    -- ⑤
    COMMIT;

EXCEPTION
    WHEN NO_DATA_FOUND THEN          -- 좌석 또는 회원이 없음
        PKG_RESV_DML.G_ALLOWED := FALSE;
        ROLLBACK;
        p_reservation_id := NULL;
        p_result_code := -20007;
    WHEN OTHERS THEN
        PKG_RESV_DML.G_ALLOWED := FALSE;
        ROLLBACK;
        p_reservation_id := NULL;
        IF SQLCODE BETWEEN -20010 AND -20001 THEN
            p_result_code := SQLCODE;   -- 트리거의 RAISE_APPLICATION_ERROR 포함
        ELSE
            p_result_code := -20007;
        END IF;
END SP_RESERVE;
/

-- 3-2. SP_RESERVATION_STATUS : 예약 상태 전이 (FR-15 ~ FR-18)
--   p_action
--     CANCEL    예약완료 → 예약취소 (본인, 입실 전)
--     CHECK_IN  예약완료 → 이용중   (본인, 입실예정 10분 전 ~ 15분 후), ACTUAL_IN = SYSDATE
--     CHECK_OUT 이용중   → 이용완료 (본인), ACTUAL_OUT = SYSDATE
--     EXPIRE    스케줄러 전용 일괄 처리. 커서 FOR 루프로 대상 예약을 한 건씩 돌며
--               입실예정+15분이 지난 '예약완료' → '노쇼'
--               퇴실예정이 지난 '이용중'      → '이용완료' (ACTUAL_OUT = END_DT)
--   [연쇄] UPDATE 마다 TRG_RESERVATION 이
--          이용중이 되면 SEAT '이용중', 이용중 → 이용완료면 SEAT '빈자리' 로 바꾸고
--          RESERVATION_LOG 에 'UPDATE' 이력을 남깁니다. (취소·노쇼는 좌석을 바꾸지 않음)
--   OUT p_processed   : 바뀐 예약 건수 (단건 동작은 0 또는 1, EXPIRE 는 처리한 건수)
--   OUT p_result_code : 성공 0, 실패 -20006 ~ -20008
--   EXPIRE 는 스케줄러 실행 기록(USER_SCHEDULER_JOB_RUN_DETAILS)에 실패가 남도록 예외를 다시 던집니다.
CREATE OR REPLACE PROCEDURE SP_RESERVATION_STATUS (
    p_action         IN  VARCHAR2,
    p_reservation_id IN  RESERVATION.RESERVATION_ID%TYPE DEFAULT NULL,
    p_member_id      IN  MEMBER.MEMBER_ID%TYPE           DEFAULT NULL,
    p_processed      OUT NUMBER,
    p_result_code    OUT NUMBER
) AS
    v_action     VARCHAR2(30) := UPPER(TRIM(p_action));
    v_member_id  RESERVATION.MEMBER_ID%TYPE;
    v_status     RESERVATION.STATUS%TYPE;
    v_start_dt   RESERVATION.START_DT%TYPE;
    v_new_status RESERVATION.STATUS%TYPE;

    /* EXPIRE 대상: 다른 세션이 잠근 행(체크인 처리 중 등)은 건너뛰고 다음 실행 때 처리 */
    CURSOR c_expire IS
        SELECT RESERVATION_ID, STATUS, END_DT
          FROM RESERVATION
         WHERE (STATUS = '예약완료' AND START_DT + (15 / 1440) < SYSDATE)
            OR (STATUS = '이용중'   AND END_DT < SYSDATE)
           FOR UPDATE SKIP LOCKED;

    /* 검사 실패: 결과 코드를 남기고 되돌린다 */
    PROCEDURE fail(p_code IN NUMBER) IS
    BEGIN
        p_result_code := p_code;
        p_processed := 0;
        PKG_RESV_DML.G_ALLOWED := FALSE;
        ROLLBACK;
    END fail;
BEGIN
    p_processed := 0;
    p_result_code := 0;

    /* ---------- EXPIRE: 순환문으로 한 건씩 처리 ---------- */
    IF v_action = 'EXPIRE' THEN
        PKG_RESV_DML.G_ALLOWED := TRUE;

        FOR r IN c_expire LOOP
            IF r.STATUS = '예약완료' THEN
                -- 입실하지 않음 → 노쇼 (좌석은 그대로)
                UPDATE RESERVATION
                   SET STATUS = '노쇼'
                 WHERE CURRENT OF c_expire;
            ELSIF r.STATUS = '이용중' THEN
                -- 퇴실하지 않음 → 퇴실예정 시각으로 자동 퇴실 (트리거가 좌석 '빈자리')
                UPDATE RESERVATION
                   SET STATUS     = '이용완료',
                       ACTUAL_OUT = r.END_DT
                 WHERE CURRENT OF c_expire;
            END IF;
            p_processed := p_processed + 1;
        END LOOP;

        PKG_RESV_DML.G_ALLOWED := FALSE;
        COMMIT;
        RETURN;
    END IF;

    /* ---------- 단건: CANCEL / CHECK_IN / CHECK_OUT ---------- */
    IF v_action NOT IN ('CANCEL', 'CHECK_IN', 'CHECK_OUT') THEN
        fail(-20007); RETURN;               -- 알 수 없는 동작
    END IF;

    -- 예약 행 잠금 (없으면 NO_DATA_FOUND → -20007)
    SELECT MEMBER_ID, STATUS, START_DT
      INTO v_member_id, v_status, v_start_dt
      FROM RESERVATION
     WHERE RESERVATION_ID = p_reservation_id
       FOR UPDATE;

    -- 공통: 본인 예약인지
    IF v_member_id <> p_member_id THEN
        fail(-20008); RETURN;
    END IF;

    -- 동작별 상태·시간 검사 → 바뀔 상태 결정
    IF v_action = 'CANCEL' THEN
        IF v_status <> '예약완료' OR SYSDATE >= v_start_dt THEN
            fail(-20007); RETURN;
        END IF;
        v_new_status := '예약취소';

    ELSIF v_action = 'CHECK_IN' THEN
        IF v_status <> '예약완료' THEN
            fail(-20007); RETURN;
        END IF;
        IF SYSDATE < v_start_dt - (10 / 1440) OR SYSDATE > v_start_dt + (15 / 1440) THEN
            fail(-20006); RETURN;
        END IF;
        v_new_status := '이용중';

    ELSE -- CHECK_OUT
        IF v_status <> '이용중' THEN
            fail(-20007); RETURN;
        END IF;
        v_new_status := '이용완료';
    END IF;

    -- 상태 변경 → TRG_RESERVATION 이 좌석 상태·이력을 이어서 처리
    PKG_RESV_DML.G_ALLOWED := TRUE;
    UPDATE RESERVATION
       SET STATUS     = v_new_status,
           ACTUAL_IN  = CASE WHEN v_action = 'CHECK_IN'  THEN SYSDATE ELSE ACTUAL_IN  END,
           ACTUAL_OUT = CASE WHEN v_action = 'CHECK_OUT' THEN SYSDATE ELSE ACTUAL_OUT END
     WHERE RESERVATION_ID = p_reservation_id;
    p_processed := SQL%ROWCOUNT;
    PKG_RESV_DML.G_ALLOWED := FALSE;

    COMMIT;

EXCEPTION
    WHEN OTHERS THEN
        PKG_RESV_DML.G_ALLOWED := FALSE;
        ROLLBACK;
        p_processed := 0;
        IF v_action = 'EXPIRE' THEN
            RAISE;
        END IF;
        IF SQLCODE BETWEEN -20010 AND -20001 THEN
            p_result_code := SQLCODE;   -- 트리거의 RAISE_APPLICATION_ERROR 포함
        ELSE
            p_result_code := -20007;    -- NO_DATA_FOUND(예약 없음) 포함
        END IF;
END SP_RESERVATION_STATUS;
/

--------------------------------------------------------------------------------
-- 4. 트리거 2개
--------------------------------------------------------------------------------

-- 4-1. TRG_RESERVATION : RESERVATION 복합 트리거 (옛 TRG_RESV_VALIDATE + TRG_RESV_SEAT_SYNC + TRG_RESV_HISTORY)
--   BEFORE EACH ROW
--     - 프로시저 밖 직접 INSERT/UPDATE 차단 (-20007), 퇴실 > 입실 (-20001)
--     - (v3 3-1) 적정인원(-20003)·사용중지(-20009) 검사는 INSERT(새 예약) 때만
--   AFTER EACH ROW
--     - (v3 3-2) 체크인 → 좌석 '이용중'('사용중지'는 그대로), 퇴실 → 좌석 '빈자리'(현재 '이용중'일 때만)
--       취소·노쇼는 좌석 상태를 바꾸지 않음
--     - RESERVATION_LOG 에 INSERT/UPDATE/DELETE 이력
CREATE OR REPLACE TRIGGER TRG_RESERVATION
FOR INSERT OR UPDATE OR DELETE ON RESERVATION
COMPOUND TRIGGER

    BEFORE EACH ROW IS
        v_capacity    SEAT.CAPACITY%TYPE;
        v_seat_status SEAT.STATUS%TYPE;
    BEGIN
        IF INSERTING OR UPDATING THEN
            -- (구 TRG_RESV_VALIDATE) 프로시저 밖 직접 DML 차단
            IF NOT PKG_RESV_DML.G_ALLOWED THEN
                RAISE_APPLICATION_ERROR(-20007, '예약은 지정된 저장프로시저로 처리해야 합니다');
            END IF;
            IF :NEW.END_DT <= :NEW.START_DT THEN
                RAISE_APPLICATION_ERROR(-20001, '영업시간 안에서만 예약할 수 있습니다');
            END IF;
        END IF;

        -- 적정인원·사용중지 검사는 신규 예약(INSERT) 때만 (3-1)
        IF INSERTING THEN
            SELECT CAPACITY, STATUS INTO v_capacity, v_seat_status
              FROM SEAT WHERE SEAT_ID = :NEW.SEAT_ID;
            IF :NEW.VISITOR_COUNT IS NULL OR :NEW.VISITOR_COUNT < 1
               OR :NEW.VISITOR_COUNT > v_capacity THEN
                RAISE_APPLICATION_ERROR(-20003, '이 좌석의 적정인원을 넘었습니다');
            END IF;
            IF v_seat_status = '사용중지' THEN
                RAISE_APPLICATION_ERROR(-20009, '현재 운영하지 않는 좌석입니다');
            END IF;
        END IF;
    END BEFORE EACH ROW;

    AFTER EACH ROW IS
    BEGIN
        -- (구 TRG_RESV_SEAT_SYNC) 체크인·퇴실 때만 좌석 상태 변경 (3-2)
        IF UPDATING('STATUS') AND :OLD.STATUS <> :NEW.STATUS THEN
            IF :NEW.STATUS = '이용중' THEN
                UPDATE SEAT SET STATUS = '이용중'
                 WHERE SEAT_ID = :NEW.SEAT_ID AND STATUS <> '사용중지';
            ELSIF :OLD.STATUS = '이용중' AND :NEW.STATUS = '이용완료' THEN
                UPDATE SEAT SET STATUS = '빈자리'
                 WHERE SEAT_ID = :NEW.SEAT_ID AND STATUS = '이용중';
            END IF;
        END IF;

        -- (구 TRG_RESV_HISTORY) 이력 기록
        IF INSERTING THEN
            INSERT INTO RESERVATION_LOG (RESERVATION_ID, ACTION, OLD_STATUS, NEW_STATUS, CHANGED_AT)
            VALUES (:NEW.RESERVATION_ID, 'INSERT', NULL, :NEW.STATUS, SYSDATE);
        ELSIF UPDATING THEN
            INSERT INTO RESERVATION_LOG (RESERVATION_ID, ACTION, OLD_STATUS, NEW_STATUS, CHANGED_AT)
            VALUES (:NEW.RESERVATION_ID, 'UPDATE', :OLD.STATUS, :NEW.STATUS, SYSDATE);
        ELSIF DELETING THEN
            INSERT INTO RESERVATION_LOG (RESERVATION_ID, ACTION, OLD_STATUS, NEW_STATUS, CHANGED_AT)
            VALUES (:OLD.RESERVATION_ID, 'DELETE', :OLD.STATUS, NULL, SYSDATE);
        END IF;
    END AFTER EACH ROW;

END TRG_RESERVATION;
/

-- 4-2. TRG_SEAT : SEAT 복합 트리거 (옛 TRG_SEAT_DELETE_GUARD 확장)
--   ① 삭제 방지 : 미래 유효 예약(예약완료·이용중, END_DT > SYSDATE)이 남은 좌석 DELETE 차단 (-20010)
--   ② 이용중 상태 보호 : '이용중' 은 체크인·퇴실 때 TRG_RESERVATION 만 바꾼다.
--        - 누가 앉아 있는 '이용중' 좌석을 직접 '빈자리'/'사용중지'로 바꾸면 차단 (-20011)
--        - 좌석을 직접 '이용중'으로 바꾸면 차단 (-20011)
--      프로시저(SP_RESERVE·SP_RESERVATION_STATUS)가 PKG_RESV_DML.G_ALLOWED 를 켠 동안의 변경은 허용합니다.
--      값이 그대로인 UPDATE(좌석번호만 수정 등)는 통과합니다.
--   구현 메모
--     - RESERVATION → SEAT 외래키가 ON DELETE CASCADE 라서 행 단위에서 RESERVATION 을 읽으면
--       ORA-04091(mutating table)이 납니다. 그래서 삭제할 때만 BEFORE STATEMENT 에서 예약 좌석을 미리 모읍니다.
--     - TRG_RESERVATION 이 SEAT 를 UPDATE 할 때(RESERVATION 이 변경 중) 이 트리거가 RESERVATION 을 읽지 않도록,
--       UPDATE 경로에서는 :OLD/:NEW 값과 G_ALLOWED 만 봅니다.
CREATE OR REPLACE TRIGGER TRG_SEAT
FOR DELETE OR UPDATE OF STATUS ON SEAT
COMPOUND TRIGGER
    TYPE t_active_seat_ids IS TABLE OF BOOLEAN INDEX BY VARCHAR2(100);
    g_active_seat_ids t_active_seat_ids;

    BEFORE STATEMENT IS
    BEGIN
        IF DELETING THEN
            g_active_seat_ids.DELETE;
            FOR r IN (
                SELECT DISTINCT SEAT_ID
                  FROM RESERVATION
                 WHERE STATUS IN ('예약완료', '이용중')
                   AND END_DT > SYSDATE
            ) LOOP
                g_active_seat_ids(TO_CHAR(r.SEAT_ID)) := TRUE;
            END LOOP;
        END IF;
    END BEFORE STATEMENT;

    BEFORE EACH ROW IS
    BEGIN
        -- ① 삭제 방지
        IF DELETING THEN
            IF g_active_seat_ids.EXISTS(TO_CHAR(:OLD.SEAT_ID)) THEN
                RAISE_APPLICATION_ERROR(-20010, '예약이 남아 있는 좌석입니다');
            END IF;

        -- ② 이용중 상태 보호 (프로시저 경유 변경은 허용)
        ELSIF UPDATING('STATUS') AND :OLD.STATUS <> :NEW.STATUS AND NOT PKG_RESV_DML.G_ALLOWED THEN
            IF :OLD.STATUS = '이용중' THEN
                RAISE_APPLICATION_ERROR(-20011, '이용 중인 좌석은 상태를 바꿀 수 없습니다');
            ELSIF :NEW.STATUS = '이용중' THEN
                RAISE_APPLICATION_ERROR(-20011, '좌석의 이용중 상태는 체크인으로만 바뀝니다');
            END IF;
        END IF;
    END BEFORE EACH ROW;

    AFTER STATEMENT IS
    BEGIN
        g_active_seat_ids.DELETE;
    END AFTER STATEMENT;
END TRG_SEAT;
/

--------------------------------------------------------------------------------
-- 5. 노쇼·자동 퇴실 스케줄러: 5분 간격으로 SP_RESERVATION_STATUS('EXPIRE') 실행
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
        JOB_TYPE        => 'PLSQL_BLOCK',
        JOB_ACTION      => 'DECLARE v_n NUMBER; v_rc NUMBER; BEGIN '
                        || 'SP_RESERVATION_STATUS(p_action => ''EXPIRE'', p_processed => v_n, p_result_code => v_rc); END;',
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

-- 프로시저 2, 트리거 2 여야 합니다
SELECT OBJECT_TYPE, COUNT(*) AS CNT
  FROM USER_OBJECTS
 WHERE OBJECT_TYPE IN ('PROCEDURE', 'TRIGGER')
 GROUP BY OBJECT_TYPE;

-- 모든 객체의 STATUS 가 VALID 여야 합니다
SELECT OBJECT_TYPE, OBJECT_NAME, STATUS
  FROM USER_OBJECTS
 WHERE OBJECT_TYPE IN ('PROCEDURE', 'TRIGGER', 'PACKAGE', 'JOB')
 ORDER BY OBJECT_TYPE, OBJECT_NAME;

-- SEAT 상태 CHECK 제약조건 확인 (STATUS = ENABLED, '예약됨' 이 없어야 함)
SELECT CONSTRAINT_NAME, STATUS, SEARCH_CONDITION
  FROM USER_CONSTRAINTS
 WHERE TABLE_NAME = 'SEAT'
   AND CONSTRAINT_NAME = 'CK_SEAT_STATUS';

-- 스케줄러 작업 확인 (ENABLED = TRUE, STATE = SCHEDULED)
SELECT JOB_NAME, JOB_TYPE, ENABLED, STATE, REPEAT_INTERVAL
  FROM USER_SCHEDULER_JOBS
 WHERE JOB_NAME = 'JOB_EXPIRE_NOSHOW';

-- 컴파일 오류 (결과가 0건이어야 합니다)
SELECT NAME, TYPE, LINE, POSITION, TEXT
  FROM USER_ERRORS
 ORDER BY NAME, SEQUENCE;

/*
오류 코드 (p_result_code / RAISE_APPLICATION_ERROR):
  -20001 영업일·영업시간 밖 (입실 정각·30분, 체류 30분 단위·최대 4시간 위반 포함)
  -20002 과거 또는 7일 초과
  -20003 인원 > 적정인원
  -20004 좌석 시간 중복
  -20005 회원의 동시간 예약 존재
  -20006 체크인 허용 시간 밖
  -20007 현재 상태에서 불가한 동작 (프로시저를 거치지 않은 직접 DML, 알 수 없는 동작 포함)
  -20008 본인 예약 아님
  -20009 사용중지 좌석
  -20010 예약 남은 좌석 삭제
  -20011 이용 중인 좌석의 상태를 직접 변경 (TRG_SEAT)

성공 결과 코드는 0 입니다.
EXPIRE 는 스케줄러(JOB_EXPIRE_NOSHOW)만 실행합니다. Java 는 SP_RESERVE 와 SP_RESERVATION_STATUS(CANCEL·CHECK_IN·CHECK_OUT)를 호출합니다.
*/
