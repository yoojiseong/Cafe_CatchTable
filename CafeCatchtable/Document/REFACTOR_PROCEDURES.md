# 작업 지시서: 저장 프로시저·트리거 통합 (15개 → 4개)

> 이 문서는 터미널의 코딩 에이전트에게 그대로 넘기는 작업 지시서입니다.
> 저장소: `https://github.com/yoojiseong/Cafe_CatchTable` / 프로젝트 루트: `CafeCatchtable/`

## 0. 배경과 목표

교수님 피드백: **"많은 수의 저장프로시저, 트리거를 복합기능을 가진 것으로 1, 2개로 줄일 것."**

현재 DB 객체는 프로시저 10개 + 트리거 5개입니다. 이것을 **프로시저 2개 + 트리거 2개**로 합칩니다.
동시에, 2차 검토에서 찾은 로직 오류(아래 3장 "v3 수정사항")도 함께 반영합니다.

**바꾸지 않는 것 (중요)**
- API(URL·요청·응답 JSON), 오류 코드 -20001 ~ -20010의 의미, 테이블 구조
- Service·Controller가 쓰는 **Caller 클래스의 public 메서드 이름과 시그니처**
  (`ReservationProcedureCaller`, `SlotProcedureCaller`, `StatsProcedureCaller`, `OwnerProcedureCaller`)
  → 내부의 `{call ...}` 문장만 바꿔서, Service·Controller·Mock 기반 테스트는 거의 그대로 통과해야 함

---

## 1. 작업 순서

```bash
cd CafeCatchtable
git fetch origin
git switch -c refactor/merge-procedures origin/develop
```

1. `Document/02_cafe_catchtable_db_build.sql` 을 2장 설계대로 다시 작성 (3장 v3 수정사항 포함)
2. `Document/03_cafe_catchtable_dummy_data.sql` 의 트리거 이름 수정 (5-6)
3. Java `jdbc` 패키지 Caller 4개 + `AuthServiceImpl.applyOwner` 수정 (4장)
4. 30분 슬롯·예약 시간 규칙에 맞춰 화면·DTO 검증 수정 (4-6)
5. 테스트 수정 및 실행 (6장)
6. 문서 수정 (5장)
7. 커밋은 단계별로 나눠서 (DB 스크립트 / Java / 화면 / 문서)

작업 중 이 지시서와 실제 코드가 다르면(메서드 이름, 컬럼 이름 등) **실제 코드를 기준으로 하고 무엇이 달랐는지 마지막에 보고**할 것.

---

## 2. 최종 DB 객체 설계

### 2-1. 최종 목록

| 종류 | 이름 | 흡수하는 기존 객체 |
|---|---|---|
| 프로시저 | `SP_CATCHTABLE_COMMAND` | SP_CREATE_RESERVATION, SP_CANCEL_RESERVATION, SP_CHECK_IN, SP_CHECK_OUT, SP_EXPIRE_NOSHOW, TRG_OWNER_ROLE |
| 프로시저 | `SP_CATCHTABLE_QUERY` | SP_GET_AVAILABLE_SLOTS, SP_ZONE_STATS, SP_OWNER_DAILY_RESERVATIONS, SP_OWNER_RESERVATION_DETAIL, SP_POPULAR_SEATS |
| 트리거 | `TRG_RESERVATION` (복합 트리거) | TRG_RESV_VALIDATE, TRG_RESV_SEAT_SYNC, TRG_RESV_HISTORY |
| 트리거 | `TRG_SEAT_DELETE_GUARD` (기존 유지) | — |
| 패키지 | `PKG_RESV_DML` (기존 유지, 보조용) | 직접 DML 차단 플래그 |
| 스케줄러 작업 | `JOB_EXPIRE_NOSHOW` | `SP_CATCHTABLE_COMMAND('EXPIRE')` 를 5분마다 실행 |

트리거는 테이블 하나에만 걸리므로 RESERVATION 1개 + SEAT 1개 = 2개가 최소입니다.

### 2-2. `SP_CATCHTABLE_COMMAND` — 데이터를 바꾸는 모든 동작

```sql
CREATE OR REPLACE PROCEDURE SP_CATCHTABLE_COMMAND (
    p_action         IN  VARCHAR2,                              -- 아래 표
    p_member_id      IN  MEMBER.MEMBER_ID%TYPE        DEFAULT NULL,
    p_reservation_id IN  RESERVATION.RESERVATION_ID%TYPE DEFAULT NULL,
    p_seat_id        IN  SEAT.SEAT_ID%TYPE            DEFAULT NULL,
    p_start_dt       IN  DATE                         DEFAULT NULL,
    p_end_dt         IN  DATE                         DEFAULT NULL,
    p_visitor_count  IN  NUMBER                       DEFAULT NULL,
    p_business_num   IN  OWNER.BUSINESS_NUM%TYPE      DEFAULT NULL,
    p_out_id         OUT NUMBER,                                -- CREATE: 새 예약번호, 그 외 NULL
    p_result_code    OUT NUMBER                                 -- 성공 0, 실패 -20001 ~ -20011
) AS
    -- 동작별 처리를 "내부 프로시저"로 나눈다 (DB 객체는 1개, 코드는 읽기 쉽게)
    PROCEDURE do_create      IS BEGIN ... END;
    PROCEDURE do_cancel      IS BEGIN ... END;
    PROCEDURE do_check_in    IS BEGIN ... END;
    PROCEDURE do_check_out   IS BEGIN ... END;
    PROCEDURE do_expire      IS BEGIN ... END;
    PROCEDURE do_owner_register IS BEGIN ... END;
BEGIN
    p_out_id := NULL;
    p_result_code := 0;
    CASE UPPER(p_action)
        WHEN 'CREATE'         THEN do_create;
        WHEN 'CANCEL'         THEN do_cancel;
        WHEN 'CHECK_IN'       THEN do_check_in;
        WHEN 'CHECK_OUT'      THEN do_check_out;
        WHEN 'EXPIRE'         THEN do_expire;
        WHEN 'OWNER_REGISTER' THEN do_owner_register;
        ELSE p_result_code := -20007;
    END CASE;
END;
/
```

| p_action | 쓰는 인자 | 내용 (기존 본문을 옮기고 3장 수정 반영) |
|---|---|---|
| `CREATE` | member_id, seat_id, start_dt, end_dt, visitor_count | 기존 `SP_CREATE_RESERVATION` 본문 + **3-4 예약 시간 규칙**. 성공 시 `p_out_id` = 예약번호 |
| `CANCEL` | reservation_id, member_id | 기존 `SP_CANCEL_RESERVATION` 본문 그대로 |
| `CHECK_IN` | reservation_id, member_id | 기존 `SP_CHECK_IN` 본문 그대로 |
| `CHECK_OUT` | reservation_id, member_id | 기존 `SP_CHECK_OUT` 본문 그대로 |
| `EXPIRE` | 없음 | 기존 `SP_EXPIRE_NOSHOW` + **3-5 자동 퇴실**. 실패 시 ROLLBACK 후 **RAISE** (스케줄러 실행 기록에 실패가 남도록) |
| `OWNER_REGISTER` | member_id, business_num | `INSERT INTO OWNER` + `UPDATE MEMBER SET ROLE='OWNER'` + COMMIT. `DUP_VAL_ON_INDEX` → **-20011** (중복 사업자번호/이미 점주). 기존 `TRG_OWNER_ROLE` 대체 |

공통 규칙 (기존과 동일하게 유지)
- 각 동작은 기존처럼 `PKG_RESV_DML.G_ALLOWED := TRUE` → DML → `FALSE` → `COMMIT`.
- 예외 처리: `NO_DATA_FOUND` → -20007, `WHEN OTHERS` → `SQLCODE BETWEEN -20011 AND -20001` 이면 그 코드, 아니면 -20007. 예외 경로에서도 `G_ALLOWED := FALSE` 와 `ROLLBACK`.
- 예외 처리는 **각 내부 프로시저 안**에 두거나 바깥 블록 하나에 모아도 됨. 단 `EXPIRE` 만은 RAISE.
- 새 오류 코드 **-20011** 은 `OWNER_REGISTER` 전용. `ErrorCode`/`ApiException.throwIfFailed` 공통 매핑에 넣지 말고 `AuthServiceImpl` 안에서만 `DUPLICATE_BUSINESS_NUM` 으로 바꿀 것 (4-5).

### 2-3. `SP_CATCHTABLE_QUERY` — 조회 전용 (커서 반환, COMMIT 없음)

```sql
CREATE OR REPLACE PROCEDURE SP_CATCHTABLE_QUERY (
    p_query          IN  VARCHAR2,                              -- 아래 표
    p_cafe_id        IN  CAFE.CAFE_ID%TYPE            DEFAULT NULL,
    p_reservation_id IN  RESERVATION.RESERVATION_ID%TYPE DEFAULT NULL,
    p_from           IN  DATE                         DEFAULT NULL,  -- 기준 날짜 또는 기간 시작(포함)
    p_to             IN  DATE                         DEFAULT NULL,  -- 기간 끝(미포함)
    p_visitor_count  IN  NUMBER                       DEFAULT NULL,
    p_cursor         OUT SYS_REFCURSOR
) AS ...
```

| p_query | 쓰는 인자 | 커서 열 (기존과 **완전히 동일**) | 원래 프로시저 |
|---|---|---|---|
| `SLOTS` | cafe_id, from(=날짜), visitor_count | SEAT_ID, SEAT_NUM, ZONE_NAME, SLOT_START, AVAILABLE | SP_GET_AVAILABLE_SLOTS (**3-3: 30분 슬롯**) |
| `ZONE_STATS` | cafe_id, from, to | ZONE_NAME, RESV_COUNT, AVG_STAY_MIN, OCCUPANCY_RATE, TURNOVER, NOSHOW_RATE | SP_ZONE_STATS |
| `OWNER_DAILY` | cafe_id, from(=날짜) | RESERVATION_ID, SEAT_ID, SEAT_NUM, ZONE_NAME, MEMBER_ID, MEMBER_NAME, PHONE, START_DT, END_DT, VISITOR_COUNT, STATUS, ACTUAL_IN, ACTUAL_OUT, CREATED_AT | SP_OWNER_DAILY_RESERVATIONS |
| `OWNER_DETAIL` | reservation_id | 위 열 + OWNER_ID | SP_OWNER_RESERVATION_DETAIL |
| `POPULAR_SEATS` | cafe_id, from, to | SEAT_ID, SEAT_NUM, ZONE_NAME, RESV_COUNT | SP_POPULAR_SEATS |

- 각 분기는 기존 프로시저의 `OPEN p_cursor FOR ...` 를 그대로 옮긴다. 휴무일·잘못된 기간일 때 빈 커서를 여는 동작도 그대로.
- 알 수 없는 `p_query` → `RAISE_APPLICATION_ERROR(-20007, '알 수 없는 조회 종류')`.
- 기존 `SP_OWNER_*`, `SP_POPULAR_SEATS` 는 `Document/04_owner_query_procedures.md` 에만 있고 02 스크립트에 없을 수 있음 → 이번에 02 스크립트로 합친다.

### 2-4. `TRG_RESERVATION` — RESERVATION 복합 트리거 (검증 + 좌석 동기화 + 이력)

아래 코드를 그대로 사용 (v3 수정 3-1, 3-2 포함).

```sql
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
```

`TRG_SEAT_DELETE_GUARD` 는 기존 복합 트리거 코드를 그대로 둔다.

### 2-5. 스케줄러 작업

`JOB_TYPE` 을 `PLSQL_BLOCK` 으로 바꾼다. 기존 작업이 있으면 지우고 다시 만든다(ORA-27475 무시).

```sql
BEGIN
    DBMS_SCHEDULER.DROP_JOB(JOB_NAME => 'JOB_EXPIRE_NOSHOW', FORCE => TRUE);
EXCEPTION WHEN OTHERS THEN IF SQLCODE <> -27475 THEN RAISE; END IF;
END;
/
BEGIN
    DBMS_SCHEDULER.CREATE_JOB(
        JOB_NAME        => 'JOB_EXPIRE_NOSHOW',
        JOB_TYPE        => 'PLSQL_BLOCK',
        JOB_ACTION      => 'DECLARE v_id NUMBER; v_rc NUMBER; BEGIN '
                        || 'SP_CATCHTABLE_COMMAND(p_action => ''EXPIRE'', p_out_id => v_id, p_result_code => v_rc); END;',
        START_DATE      => SYSTIMESTAMP,
        REPEAT_INTERVAL => 'FREQ=MINUTELY;INTERVAL=5',
        ENABLED         => TRUE,
        COMMENTS        => '5분마다 노쇼 처리 및 퇴실예정이 지난 이용중 예약 자동 퇴실');
END;
/
```

### 2-6. 기존 DB에서 옮겨 오기 (02 스크립트 맨 앞에 넣기)

이미 구축된 DB에서도 02 스크립트 하나로 바뀌도록, 맨 앞에서 옛 객체를 지운다(없으면 무시).

```sql
BEGIN
    FOR o IN (SELECT OBJECT_TYPE, OBJECT_NAME FROM USER_OBJECTS
               WHERE (OBJECT_TYPE = 'PROCEDURE' AND OBJECT_NAME IN (
                        'SP_CREATE_RESERVATION','SP_CANCEL_RESERVATION','SP_CHECK_IN','SP_CHECK_OUT',
                        'SP_EXPIRE_NOSHOW','SP_GET_AVAILABLE_SLOTS','SP_ZONE_STATS',
                        'SP_OWNER_DAILY_RESERVATIONS','SP_OWNER_RESERVATION_DETAIL','SP_POPULAR_SEATS'))
                  OR (OBJECT_TYPE = 'TRIGGER' AND OBJECT_NAME IN (
                        'TRG_RESV_VALIDATE','TRG_RESV_SEAT_SYNC','TRG_RESV_HISTORY','TRG_OWNER_ROLE')))
    LOOP
        EXECUTE IMMEDIATE 'DROP ' || o.OBJECT_TYPE || ' ' || o.OBJECT_NAME;
    END LOOP;
END;
/
```

스크립트 전체는 **두 번 실행해도 오류가 나지 않게** 작성한다 (CHECK 제약 ORA-02264, 인덱스 ORA-00955/ORA-01408, 작업 ORA-27475 는 무시).

---

## 3. 함께 반영할 v3 수정사항 (2차 검토 결과)

현재 `develop` 의 02 스크립트는 2차 버전이라 아래 오류가 남아 있다. 합치면서 함께 고친다.

| # | 위치 | 수정 |
|---|---|---|
| 3-0 | 스크립트 맨 앞 (2-6 다음) | 데이터 정리: `UPDATE SEAT SET STATUS='빈자리' WHERE STATUS NOT IN ('빈자리','이용중','사용중지') OR STATUS IS NULL;` / `ALTER TABLE SEAT MODIFY (STATUS DEFAULT '빈자리');` / `UPDATE CAFE SET END_TIME='23:59' WHERE END_TIME='24:00';` / `COMMIT;` → 그 뒤 `CK_SEAT_STATUS` CHECK(`'빈자리','이용중','사용중지'`) 추가 |
| 3-1 | TRG_RESERVATION | 적정인원·사용중지 검사는 INSERT 때만 (2-4 코드에 반영됨). UPDATE 때도 검사하면 사용중지 좌석의 기존 예약 취소·퇴실·노쇼가 막히고 노쇼 일괄 처리 전체가 실패함 |
| 3-2 | TRG_RESERVATION | 좌석 상태는 체크인 → '이용중', 퇴실 → '빈자리' 만. 취소·노쇼는 좌석을 바꾸지 않음, '사용중지'는 건드리지 않음 (2-4 코드에 반영됨) |
| 3-3 | QUERY `SLOTS` | 1시간 → **30분 슬롯**: `(LEVEL-1)/24` → `/48`, `FLOOR(...*24)` → `*48`, `+ (1/24)` → `+ (1/48)` |
| 3-4 | COMMAND `CREATE` | 영업시간 검사 뒤에 추가: 입실 `MI` 가 `00`/`30` 이고 `SS`=`00`, 체류분 `ROUND((end-start)*1440)` 이 30의 배수이며 240 이하. 위반 시 -20001 |
| 3-5 | COMMAND `EXPIRE` | 노쇼 UPDATE 다음에 추가: `UPDATE RESERVATION SET STATUS='이용완료', ACTUAL_OUT=END_DT WHERE STATUS='이용중' AND END_DT < SYSDATE;` |

---

## 4. Java 변경

### 4-1. 공통 도우미 추가: `jdbc/CatchtableProcedure.java` (신규)

호출 문장과 인자 순서를 한곳에 모아 실수를 막는다.

```java
package academic.cafecatchtable.jdbc;

/** SP_CATCHTABLE_COMMAND / SP_CATCHTABLE_QUERY 호출 문장과 인자 바인딩 도우미 */
final class CatchtableProcedure {
    private CatchtableProcedure() {}

    // 1 action, 2 member_id, 3 reservation_id, 4 seat_id, 5 start_dt, 6 end_dt,
    // 7 visitor_count, 8 business_num, OUT 9 out_id, OUT 10 result_code
    static final String COMMAND_SQL = "{call SP_CATCHTABLE_COMMAND(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)}";

    // 1 query, 2 cafe_id, 3 reservation_id, 4 from, 5 to, 6 visitor_count, OUT 7 cursor
    static final String QUERY_SQL = "{call SP_CATCHTABLE_QUERY(?, ?, ?, ?, ?, ?, ?)}";

    /** null 이면 setNull(Types.xxx), 아니면 값 설정 — setLong/setTimestamp/setInt/setString 용 오버로드 작성 */
    static void bindCommand(java.sql.CallableStatement cs, String action, String memberId, Long reservationId,
                            Long seatId, java.time.LocalDateTime startDt, java.time.LocalDateTime endDt,
                            Integer visitorCount, String businessNum) throws java.sql.SQLException { /* 구현 */ }

    static void bindQuery(java.sql.CallableStatement cs, String query, Long cafeId, Long reservationId,
                          java.time.LocalDateTime from, java.time.LocalDateTime to,
                          Integer visitorCount) throws java.sql.SQLException { /* 구현, 7번은 registerOutParameter(7, Types.REF_CURSOR) */ }
}
```

### 4-2. `ReservationProcedureCaller`

- public 메서드 4개(`createReservation`, `cancelReservation`, `checkIn`, `checkOut`)의 **시그니처는 그대로**.
- 내부를 `COMMAND_SQL` 호출로 바꾼다. action 은 각각 `CREATE` / `CANCEL` / `CHECK_IN` / `CHECK_OUT`.
- `createReservation`: OUT 9 → `reservationId`(wasNull 이면 null), OUT 10 → `resultCode`. 기존 `CreateReservationResult` 그대로 사용.
- `expireNoshow()` 는 어디서도 호출하지 않고(검색 결과 사용처 없음) 스케줄러가 대신 실행하므로 **삭제**.
- 클래스·메서드 Javadoc 의 옛 프로시저·트리거 이름을 새 이름으로 고친다.
- `dataSource.getConnection()` + try-with-resources 방식, `@Transactional` 없음은 그대로 유지 (프로시저가 COMMIT 함).

### 4-3. `SlotProcedureCaller.getAvailableSlots`

`QUERY_SQL` + `SLOTS`. 날짜는 `from = date.atStartOfDay()`. 커서 열 이름은 동일하므로 `SlotRow` 매핑은 그대로.

### 4-4. `StatsProcedureCaller.getZoneStats`, `OwnerProcedureCaller`

- `getZoneStats` → `ZONE_STATS` (from, toExclusive 그대로 넘김).
- `findDailyReservations` → `OWNER_DAILY` (from = `date.atStartOfDay()`).
- `findReservationWithOwner` → `OWNER_DETAIL`.
- `findTopSeats` → `POPULAR_SEATS` (to 는 지금처럼 `to.plusDays(1).atStartOfDay()`).
- 커서 열 매핑(`toReservation` 등)은 그대로. `JdbcTemplate.execute(CallableStatementCallback)` 방식도 그대로.
- `StatsProcedureCaller` 의 Javadoc 중 "인기 좌석은 프로시저가 아니라 SELECT" 문구는 사실이 아니므로 고친다.

### 4-5. 점주 신청: `OwnerProcedureCaller.registerOwner` (신규) + `AuthServiceImpl.applyOwner`

```java
/** A-06 점주 신청 → SP_CATCHTABLE_COMMAND('OWNER_REGISTER'). 반환: 결과 코드 (0, -20011 등) */
public int registerOwner(String memberId, String businessNum) { ... COMMAND_SQL ... }
```

`AuthServiceImpl.applyOwner` 변경:
- `ownerRepository.saveAndFlush(Owner.of(...))` → `ownerProcedureCaller.registerOwner(memberId, req.businessNum())`
- 기존 사전 검사(`existsById` → `ALREADY_OWNER`, `existsByBusinessNum` → `DUPLICATE_BUSINESS_NUM`)는 그대로 둔다.
- 결과 코드: `0` 정상, `-20011` → `ApiException(ErrorCode.DUPLICATE_BUSINESS_NUM)`, 그 밖의 음수 → 기존 `ApiException.throwIfFailed` 사용.
- 프로시저가 COMMIT 하므로 `applyOwner` 의 `@Transactional` 은 **제거**(JPA 트랜잭션과 섞이지 않게). 사전 검사·`findRoleById` 는 Repository 기본 트랜잭션으로 충분.
- 주석의 "TRG_OWNER_ROLE 이 ROLE 을 바꾼다" → "SP_CATCHTABLE_COMMAND('OWNER_REGISTER') 가 OWNER INSERT 와 ROLE 변경을 한 번에 처리".
- `DataIntegrityViolationException` catch 는 더 이상 필요 없으면 제거.

### 4-6. 30분 슬롯·예약 시간 규칙 (화면·DTO)

DB가 30분 슬롯과 시간 규칙(3-3, 3-4)을 쓰게 되므로 맞춰야 한다. 먼저 아래 파일에서 1시간 가정을 찾는다.

```bash
grep -rn -E "stayMinutes|slot|60|1시간|hour" src/main/resources/templates/reserve.html src/main/resources/static/js/app.js src/main/java/academic/cafecatchtable/dto/ReservationDto.java src/main/java/academic/cafecatchtable/serviceimpl/*.java
```

- 슬롯 그리드·시간 라벨·슬롯 끝 시각 계산을 30분 단위로.
- 체류시간 선택지: 30, 60, …, 240분.
- 예약 생성 요청 DTO: `stayMinutes` 에 `@Min(30) @Max(240)` + 30의 배수 검사, `startDt` 는 분이 0 또는 30, 초 0 (`@AssertTrue` 메서드 등). 이미 다른 방식으로 검증하고 있으면 그 방식을 따른다.
- -20001 의 사용자 메시지가 "영업시간 안에서만…" 이면 "예약할 수 없는 시간입니다 (영업시간·30분 단위·최대 4시간)" 으로 넓힌다 (`ErrorCode` 등 메시지 정의 위치).

---

## 5. 문서·스크립트 수정

| 파일 | 수정 |
|---|---|
| `Document/02_cafe_catchtable_db_build.sql` | 2장·3장대로 전체 재작성. 헤더 주석에 "프로시저 2개, 트리거 2개" 와 동작/조회 종류 표 |
| `Document/03_cafe_catchtable_dummy_data.sql` | `ALTER TRIGGER TRG_RESV_VALIDATE DISABLE/ENABLE` → `TRG_RESERVATION`. 단, 이 트리거를 끄면 이력·좌석 동기화도 꺼진다는 주석 추가. 더 나은 방법: 트리거를 끄지 말고 예약 INSERT 들을 `BEGIN PKG_RESV_DML.G_ALLOWED := TRUE; ... PKG_RESV_DML.G_ALLOWED := FALSE; END;` 로 감싸기 (가능하면 이쪽) |
| `Document/04_owner_query_procedures.md` | 맨 위에 "SP_CATCHTABLE_QUERY 의 OWNER_DAILY / OWNER_DETAIL / POPULAR_SEATS 로 통합됨" 안내 추가 (본문은 참고용으로 남김) |
| `Document/05_jdbc_package_guide.md` | Caller ↔ 프로시저 표를 새 이름·동작 값으로 |
| `Document/DB_SETUP_GUIDE.md` | 6장 객체 표, 7장 확인 쿼리, 8장 샘플 데이터(`TRG_OWNER_ROLE` 언급, `SP_CREATE_RESERVATION(` 호출 예시) 를 새 이름으로. "1시간 슬롯" → "30분 슬롯". `GRANT CREATE JOB TO CAFE_CATCHTABLE;` 필요하다는 안내 |

---

## 6. 테스트·검증

### 6-1. 테스트 코드

- `src/test/java/.../jdbc/ProcedureCallerContractTest.java`: 실제 Oracle 대상 계약 테스트. `@DisplayName` 의 옛 이름을 새 이름(예: `COMMAND CREATE`)으로. **30분 슬롯에 맞게 기대값 수정**. 자동 퇴실(3-5), 취소 시 좌석 상태 유지(3-2), 사용중지 좌석의 기존 예약 취소 가능(3-1) 테스트를 추가.
- `controller/ReservationApiTest.java`: `TRG_RESV_VALIDATE` → `TRG_RESERVATION` (표시 이름·주석).
- `controller/AuthApiTest.java`: 점주 신청이 프로시저로 바뀐 것 반영 (Mock 이면 `registerOwner` 스텁, 실제 DB 테스트면 ROLE 확인 그대로).
- `controller/OwnerApiTest.java`, `controller/CafeApiTest.java`: 주석·표시 이름만.
- 실행:

```bash
./gradlew clean compileJava
./gradlew test
```

Oracle 이 없는 환경에서는 `OracleAvailable` 조건으로 통합 테스트가 건너뛰어질 수 있다. 건너뛴 테스트가 있으면 목록을 보고할 것.

### 6-2. DB 확인 (SQL Developer, CAFE_CATCHTABLE)

```sql
-- 프로시저 2, 트리거 2 여야 함
SELECT OBJECT_TYPE, COUNT(*) FROM USER_OBJECTS
 WHERE OBJECT_TYPE IN ('PROCEDURE','TRIGGER') GROUP BY OBJECT_TYPE;

SELECT OBJECT_NAME, OBJECT_TYPE, STATUS FROM USER_OBJECTS
 WHERE OBJECT_TYPE IN ('PROCEDURE','TRIGGER','PACKAGE','JOB') ORDER BY 2, 1;   -- 모두 VALID

SELECT * FROM USER_ERRORS;                                                       -- 0건

SELECT JOB_NAME, ENABLED, STATE FROM USER_SCHEDULER_JOBS;                        -- TRUE / SCHEDULED
```

### 6-3. 동작 시나리오 (수동 또는 테스트로)

| # | 시나리오 | 기대 |
|---|---|---|
| 1 | CREATE 14:10 입실 | -20001 |
| 2 | CREATE 14:00, 체류 45분 / 5시간 | -20001 |
| 3 | CREATE 14:00, 체류 90분 | 0, 예약번호 반환, SLOTS 에서 14:00·14:30·15:00 = 'N' |
| 4 | 같은 좌석·시간 두 세션 동시 CREATE | 1건 0, 1건 -20004 |
| 5 | A 체크인 중인 좌석의 다른 예약 CANCEL | 좌석 계속 '이용중' |
| 6 | 좌석을 '사용중지'로 바꾼 뒤 기존 예약 CANCEL | 0, 좌석 계속 '사용중지' |
| 7 | '사용중지' 좌석에 CREATE | -20009 |
| 8 | 체크인 후 퇴실 안 하고 퇴실예정+5분 | '이용완료', ACTUAL_OUT = END_DT, 좌석 '빈자리' |
| 9 | 체크인 안 하고 입실예정+20분 | '노쇼', 좌석 변화 없음 |
| 10 | RESERVATION 직접 INSERT | ORA-20007 |
| 11 | 미래 예약이 있는 좌석 DELETE | ORA-20010 |
| 12 | OWNER_REGISTER 정상 / 같은 사업자번호 재등록 | 0 + ROLE='OWNER' / -20011 |
| 13 | QUERY 5종 각각 | 기존 프로시저와 같은 열·같은 결과 (SLOTS 는 30분 간격) |

---

## 7. 완료 보고에 포함할 것

1. 바뀐 파일 목록과 커밋 목록
2. 6-2 확인 쿼리 결과 (프로시저 2 / 트리거 2)
3. `./gradlew test` 결과 (통과·실패·건너뜀 개수)
4. 이 지시서와 실제 코드가 달라서 다르게 처리한 부분
5. 1차 보고서에서 고쳐야 할 표 (2.4 저장 프로시저 표·트리거 표, 클라이언트 표 '호출' 칸, 3.2 팀 세부 역할의 프로시저 개수) — 새 구조 기준 문구 초안
