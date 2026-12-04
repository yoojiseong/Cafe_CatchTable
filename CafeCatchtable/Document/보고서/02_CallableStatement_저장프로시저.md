# 2. CallableStatement — 웹의 JDBC 프로그램에서 저장 프로시저를 실행하고 결과를 확인하는 사례

> 카페 캐치테이블 (Spring Boot 4.1 · Oracle 18c XE)
> 프로시저 정의: `Document/02_cafe_catchtable_db_build.sql` 3-1, 3-2

---

## 2.1 미리 만들어 둔 저장 프로시저 2개

여러 개의 단순 프로시저 대신, **여러 단계가 한 트랜잭션 안에서 이어지는 기능만** 프로시저 2개로 만들었다.
단순 조회는 PreparedStatement(보고서 1장 참고), 점주 등록은 JPA 트랜잭션으로 처리한다.

| 프로시저 | 하는 일 (한 번 호출로 이어지는 단계) | 파라미터 | 결과를 돌려주는 방법 |
|---|---|---|---|
| `SP_RESERVE` | 예약 생성: 좌석·회원 행 잠금 → 검사 7단계 → INSERT → **(트리거) 이력 기록** → COMMIT | IN 5개, **OUT `p_reservation_id`, OUT `p_result_code`** | OUT 파라미터 (0 = 성공, 음수 = 실패 사유) |
| `SP_RESERVATION_STATUS` | 상태 전이: 취소·체크인·퇴실(단건), 노쇼·자동 퇴실(**커서 루프로 일괄**) → **(트리거) 좌석 상태 변경 + 이력 기록** → COMMIT | IN 3개, **OUT `p_processed`, OUT `p_result_code`** | OUT 파라미터 (바뀐 건수, 결과 코드) |

```sql
CREATE OR REPLACE PROCEDURE SP_RESERVE (
    p_member_id      IN  MEMBER.MEMBER_ID%TYPE,
    p_seat_id        IN  SEAT.SEAT_ID%TYPE,
    p_start_dt       IN  DATE,
    p_end_dt         IN  DATE,
    p_visitor_count  IN  NUMBER,
    p_reservation_id OUT RESERVATION.RESERVATION_ID%TYPE,  -- 성공 시 새 예약번호, 실패 시 NULL
    p_result_code    OUT NUMBER                            -- 0 성공, -20001 ~ -20009 실패
);

CREATE OR REPLACE PROCEDURE SP_RESERVATION_STATUS (
    p_action         IN  VARCHAR2,                         -- CANCEL | CHECK_IN | CHECK_OUT | EXPIRE
    p_reservation_id IN  RESERVATION.RESERVATION_ID%TYPE DEFAULT NULL,
    p_member_id      IN  MEMBER.MEMBER_ID%TYPE           DEFAULT NULL,
    p_processed      OUT NUMBER,                           -- 바뀐 예약 건수
    p_result_code    OUT NUMBER                            -- 0 성공, -20006 ~ -20008 실패
);
```

### 프로시저 안에서 쓰는 PL/SQL 제어 구조 (SQL 한 문장으로는 할 수 없는 것)

| 구조 | 위치 | 용도 |
|---|---|---|
| `IF … THEN … ELSIF … END IF` | SP_RESERVE 검사 7단계, SP_RESERVATION_STATUS 동작별 검사 | 규칙 위반이면 오류 코드를 정하고 중단 |
| `FOR r IN c_expire LOOP … END LOOP` | SP_RESERVATION_STATUS('EXPIRE') | 만료 대상 예약을 한 건씩 돌며 상태별로 다르게 처리 (순환문) |
| `CURSOR … FOR UPDATE SKIP LOCKED` / `WHERE CURRENT OF` | EXPIRE | 다른 사용자가 처리 중인 행은 건너뛰고, 지금 가리키는 행만 수정 |
| `SELECT … FOR UPDATE` | 두 프로시저 | 같은 좌석·회원·예약에 대한 동시 요청을 줄 세움 |
| `RETURN` (조기 종료) | 검사 실패 시 | 이후 단계 실행 안 함 |
| `COMMIT` / `ROLLBACK` | 두 프로시저 | 모든 단계가 성공해야 반영 |
| `EXCEPTION WHEN OTHERS` + `SQLCODE` | 두 프로시저 | 트리거가 던진 오류(-200xx)를 결과 코드로 바꿔 돌려줌 |
| `SQL%ROWCOUNT` | SP_RESERVATION_STATUS | 실제로 바뀐 건수를 OUT 으로 돌려줌 |

**저장 프로시저를 쓴 이유**
- 예약 생성은 "좌석·회원 행 잠금 → 7가지 규칙 검사 → INSERT → 이력 → COMMIT" 이 **한 트랜잭션 안에서 원자적으로** 일어나야 한다. 프로시저로 만들면 웹 서버가 여러 대여도 같은 좌석에 대한 동시 예약이 DB에서 직렬화된다.
- 노쇼 처리는 웹이 아니라 DBMS_SCHEDULER 가 같은 프로시저(`EXPIRE`)를 5분마다 실행한다. 상태 전이 규칙이 DB 한곳에 모인다.

---

## 2.2 웹 → JDBC → 프로시저 호출 흐름

```
[reserve.html] 예약하기 클릭
   │ fetch POST /api/reservations  {"seatId":12,"startDt":"2026-12-05T14:00","stayMinutes":120,"visitorCount":2}
   ▼
ReservationApiController.create          ← 세션에서 회원 ID를 꺼낸다 (요청 본문에서 받지 않음)
   ▼
ReservationServiceImpl.create            ← Bean Validation 통과 후 endDt = startDt + 120분 계산
   ▼
ReservationProcedureCaller.createReservation
   │ con.prepareCall("{call SP_RESERVE(?, ?, ?, ?, ?, ?, ?)}")
   │ IN 1~5 바인딩 → registerOutParameter(6, 7) → execute()
   ▼
Oracle SP_RESERVE                        ← 잠금 → 검사 → INSERT → [TRG_RESERVATION 이력] → COMMIT
   │ OUT p_reservation_id = 1234, p_result_code = 0
   ▼
cs.getLong(6), cs.getInt(7)  →  CreateReservationResult(1234, 0)
   ▼
ApiException.throwIfFailed(0) 통과 → 예약 1234 를 다시 조회해 201 Created 응답
```

---

## 2.3 사례 ① 예약 생성 (SP_RESERVE) — OUT 파라미터로 결과 확인

### Java 코드

```java
// jdbc/CatchtableProcedure.java
static final String RESERVE_SQL = "{call SP_RESERVE(?, ?, ?, ?, ?, ?, ?)}";
static final int RESERVE_OUT_ID = 6;
static final int RESERVE_RESULT_CODE = 7;

static void bindReserve(CallableStatement cs, String memberId, Long seatId,
                        LocalDateTime startDt, LocalDateTime endDt, int visitorCount) throws SQLException {
    cs.setString(1, memberId);
    cs.setLong(2, seatId);
    setTimestamp(cs, 3, startDt);
    setTimestamp(cs, 4, endDt);
    cs.setInt(5, visitorCount);
    cs.registerOutParameter(RESERVE_OUT_ID, Types.NUMERIC);       // OUT 등록
    cs.registerOutParameter(RESERVE_RESULT_CODE, Types.INTEGER);
}
```

```java
// jdbc/ReservationProcedureCaller.java
public CreateReservationResult createReservation(String memberId, Long seatId,
                                                 LocalDateTime startDt, LocalDateTime endDt, int visitorCount) {
    try (Connection con = dataSource.getConnection();
         CallableStatement cs = con.prepareCall(RESERVE_SQL)) {

        bindReserve(cs, memberId, seatId, startDt, endDt, visitorCount);
        cs.execute();

        long id = cs.getLong(RESERVE_OUT_ID);
        Long reservationId = cs.wasNull() ? null : id;      // 실패하면 프로시저가 NULL 을 돌려준다
        return new CreateReservationResult(reservationId, cs.getInt(RESERVE_RESULT_CODE));

    } catch (SQLException e) {
        throw new RuntimeException("SP_RESERVE 호출 실패", e);
    }
}
```

```java
// serviceimpl/ReservationServiceImpl.java — 결과 코드 확인
CreateReservationResult result = procedureCaller.createReservation(
        memberId, req.seatId(), startDt, endDt, req.visitorCount());
ApiException.throwIfFailed(result.resultCode());     // 0 이 아니면 ErrorCode 로 바꿔 HTTP 오류
ReservationRow row = reservationRepository.findRowById(result.reservationId()).orElseThrow(...);
return toResponse(row, null);                        // 201 Created
```

### 프로시저 안에서 이어지는 단계

```sql
-- ① 잠금
SELECT SEAT_ID   INTO v_locked_seat  FROM SEAT   WHERE SEAT_ID   = p_seat_id   FOR UPDATE;
SELECT MEMBER_ID INTO v_member_check FROM MEMBER WHERE MEMBER_ID = p_member_id FOR UPDATE;
-- ② 검사 7단계 (하나라도 걸리면 fail → RETURN)
IF v_seat_status = '사용중지'                              THEN fail(-20009); RETURN; END IF;
IF p_start_dt <= SYSDATE OR p_start_dt > SYSDATE + 7      THEN fail(-20002); RETURN; END IF;
IF p_visitor_count > v_capacity                           THEN fail(-20003); RETURN; END IF;
-- 영업 요일 / 영업 시간 / 입실 HH:00·HH:30, 30분 단위, 최대 240분     → -20001
-- 같은 좌석 시간 겹침 (p_start_dt < END_DT AND p_end_dt > START_DT)   → -20004
-- 같은 회원 시간 겹침                                                  → -20005
-- ③ INSERT  → ④ TRG_RESERVATION: 적정인원·사용중지 재확인 + RESERVATION_LOG 'INSERT'
PKG_RESV_DML.G_ALLOWED := TRUE;
INSERT INTO RESERVATION (...) VALUES (..., '예약완료', SYSDATE) RETURNING RESERVATION_ID INTO p_reservation_id;
PKG_RESV_DML.G_ALLOWED := FALSE;
-- ⑤
COMMIT;
```

`fail(code)` 는 `p_result_code := code; ROLLBACK;` 이다. 검사에 걸리면 예외를 던지지 않고 **결과 코드만 돌려준다.** 그래서 Java는 정상적인 규칙 위반을 `SQLException` 이 아니라 OUT 값으로 받는다. 트리거가 `RAISE_APPLICATION_ERROR` 로 막은 경우도 `EXCEPTION WHEN OTHERS` 에서 `SQLCODE` 를 결과 코드로 바꿔 준다.

### 결과 확인

| 상황 | OUT p_reservation_id | OUT p_result_code | 웹 응답 |
|---|---|---|---|
| 정상 | 새 예약번호 | 0 | **201** + 예약 정보 |
| 이미 예약된 시간 | NULL | -20004 | **409** `{"code":"RESV_TIME_CONFLICT","dbCode":-20004,"message":"이미 예약된 시간입니다"}` |
| 적정인원 초과 | NULL | -20003 | **422** `OVER_CAPACITY` |
| 영업시간 밖 / 14:10 입실 | NULL | -20001 | **422** `OUT_OF_BUSINESS_HOURS` |
| 8일 뒤 | NULL | -20002 | **422** `OUT_OF_BOOKING_RANGE` |
| 사용중지 좌석 | NULL | -20009 | **422** `SEAT_DISABLED` |

화면(`reserve.html`)은 응답의 `message` 를 그대로 보여 준다. 성공하면 내 예약 화면으로 이동한다.

---

## 2.4 사례 ② 체크인·취소·퇴실 (SP_RESERVATION_STATUS) — 상태 전이와 연쇄 변경

```java
// jdbc/ReservationProcedureCaller.java
static final String STATUS_SQL = "{call SP_RESERVATION_STATUS(?, ?, ?, ?, ?)}";   // CatchtableProcedure

public int checkIn(Long reservationId, String memberId)           { return changeStatus(CHECK_IN,  reservationId, memberId); }
public int cancelReservation(Long reservationId, String memberId) { return changeStatus(CANCEL,    reservationId, memberId); }
public int checkOut(Long reservationId, String memberId)          { return changeStatus(CHECK_OUT, reservationId, memberId); }

private int changeStatus(String action, Long reservationId, String memberId) {
    try (Connection con = dataSource.getConnection();
         CallableStatement cs = con.prepareCall(STATUS_SQL)) {
        bindStatus(cs, action, reservationId, memberId);   // IN 1~3, OUT 4(p_processed), 5(p_result_code) 등록
        cs.execute();
        return cs.getInt(STATUS_RESULT_CODE);
    } catch (SQLException e) {
        throw new RuntimeException("SP_RESERVATION_STATUS(" + action + ") 호출 실패", e);
    }
}
```

```sql
-- 프로시저 안: 잠금 → 공통 검사 → 동작별 분기 → UPDATE 한 번
SELECT MEMBER_ID, STATUS, START_DT INTO ... FROM RESERVATION WHERE RESERVATION_ID = p_reservation_id FOR UPDATE;
IF v_member_id <> p_member_id THEN fail(-20008); RETURN; END IF;

IF v_action = 'CANCEL' THEN
    IF v_status <> '예약완료' OR SYSDATE >= v_start_dt THEN fail(-20007); RETURN; END IF;
    v_new_status := '예약취소';
ELSIF v_action = 'CHECK_IN' THEN
    IF v_status <> '예약완료' THEN fail(-20007); RETURN; END IF;
    IF SYSDATE < v_start_dt - 10/1440 OR SYSDATE > v_start_dt + 15/1440 THEN fail(-20006); RETURN; END IF;
    v_new_status := '이용중';
ELSE -- CHECK_OUT
    IF v_status <> '이용중' THEN fail(-20007); RETURN; END IF;
    v_new_status := '이용완료';
END IF;

UPDATE RESERVATION
   SET STATUS     = v_new_status,
       ACTUAL_IN  = CASE WHEN v_action = 'CHECK_IN'  THEN SYSDATE ELSE ACTUAL_IN  END,
       ACTUAL_OUT = CASE WHEN v_action = 'CHECK_OUT' THEN SYSDATE ELSE ACTUAL_OUT END
 WHERE RESERVATION_ID = p_reservation_id;      -- → TRG_RESERVATION 이 SEAT 상태와 LOG 를 이어서 변경
COMMIT;
```

```java
// 서비스: 결과 코드를 확인하고, 프로시저가 COMMIT 한 최신 상태를 다시 읽어 응답
public StatusResponse checkIn(String memberId, Long reservationId) {
    ensureExists(reservationId);                                              // 없으면 404
    ApiException.throwIfFailed(procedureCaller.checkIn(reservationId, memberId));
    return statusOf(reservationId);   // {"reservationId":..,"status":"이용중","actualIn":"...","actualOut":null}
}
```

| 동작 | 프로시저 검사 | RESERVATION 변경 | 트리거가 이어서 바꾸는 것 | 실패 코드 |
|---|---|---|---|---|
| CANCEL | 본인, '예약완료', 입실 전 | STATUS='예약취소' | LOG 'UPDATE' (좌석은 그대로) | -20008, -20007 |
| CHECK_IN | 본인, '예약완료', 입실예정 10분 전 ~ 15분 후 | ACTUAL_IN=SYSDATE, STATUS='이용중' | **SEAT '이용중'**, LOG | -20008, -20007, **-20006** |
| CHECK_OUT | 본인, '이용중' | ACTUAL_OUT=SYSDATE, STATUS='이용완료' | **SEAT '빈자리'**, LOG | -20008, -20007 |

예) 입실 30분 전에 체크인 버튼을 누르면 → `p_result_code = -20006` → **422** "입실 10분 전부터 15분 후까지 체크인할 수 있습니다".

---

## 2.5 사례 ③ 노쇼·자동 퇴실 (SP_RESERVATION_STATUS('EXPIRE')) — 커서 루프

웹이 아니라 DB 스케줄러 `JOB_EXPIRE_NOSHOW` 가 5분마다 호출한다.

```sql
CURSOR c_expire IS
    SELECT RESERVATION_ID, STATUS, END_DT
      FROM RESERVATION
     WHERE (STATUS = '예약완료' AND START_DT + (15 / 1440) < SYSDATE)
        OR (STATUS = '이용중'   AND END_DT < SYSDATE)
       FOR UPDATE SKIP LOCKED;          -- 지금 체크인 중인 행 등은 건너뛰고 다음 실행 때 처리

PKG_RESV_DML.G_ALLOWED := TRUE;
FOR r IN c_expire LOOP
    IF r.STATUS = '예약완료' THEN       -- 입실하지 않음 → 노쇼 (좌석은 그대로)
        UPDATE RESERVATION SET STATUS = '노쇼' WHERE CURRENT OF c_expire;
    ELSIF r.STATUS = '이용중' THEN      -- 퇴실하지 않음 → 퇴실예정 시각으로 자동 퇴실 (트리거가 좌석 '빈자리')
        UPDATE RESERVATION SET STATUS = '이용완료', ACTUAL_OUT = r.END_DT WHERE CURRENT OF c_expire;
    END IF;
    p_processed := p_processed + 1;
END LOOP;
PKG_RESV_DML.G_ALLOWED := FALSE;
COMMIT;
```

루프 안에서 예약마다 상태를 보고 `IF` 로 처리 방법을 고른다. UPDATE 가 실행될 때마다 행 단위 트리거 `TRG_RESERVATION` 이 좌석 상태와 이력을 이어서 바꾼다. 실패하면 `RAISE` 로 예외를 다시 던져 `USER_SCHEDULER_JOB_RUN_DETAILS` 에 실패가 기록된다.

---

## 2.6 DB에서 직접 확인하는 방법 (SQL Developer)

웹을 거치지 않고 같은 프로시저를 실행해 결과를 확인할 수 있다.

```sql
SET SERVEROUTPUT ON
DECLARE
    v_id NUMBER;
    v_rc NUMBER;
BEGIN
    SP_RESERVE(
        p_member_id      => 'user1',
        p_seat_id        => 1,
        p_start_dt       => TRUNC(SYSDATE) + 1 + 14/24,     -- 내일 14:00
        p_end_dt         => TRUNC(SYSDATE) + 1 + 16/24,     -- 내일 16:00
        p_visitor_count  => 2,
        p_reservation_id => v_id,
        p_result_code    => v_rc);
    DBMS_OUTPUT.PUT_LINE('result_code=' || v_rc || ', reservation_id=' || v_id);
END;
/
-- 같은 블록을 한 번 더 실행하면 같은 좌석·시간이므로 result_code=-20004, reservation_id= (NULL)

DECLARE
    v_n  NUMBER;
    v_rc NUMBER;
BEGIN
    SP_RESERVATION_STATUS(p_action => 'CANCEL', p_reservation_id => :id, p_member_id => 'user1',
                          p_processed => v_n, p_result_code => v_rc);
    DBMS_OUTPUT.PUT_LINE('result_code=' || v_rc || ', processed=' || v_n);
END;
/
-- 이력 확인: SELECT * FROM RESERVATION_LOG WHERE RESERVATION_ID = :id ORDER BY CHANGED_AT;
```

(회원 ID·좌석 ID는 더미 데이터에 있는 값으로 바꿔 실행한다. 프로시저가 COMMIT 하므로 테스트 뒤에는 그 예약을 취소하거나 03 더미 스크립트를 다시 실행한다.)

---

## 2.7 자동 테스트로 확인

`src/test/java/academic/cafecatchtable/jdbc/JdbcContractTest.java` 는 실제 Oracle 에 대해 프로시저를 호출하고 결과를 확인한다(14개 모두 통과, 그중 프로시저 9개).

| 테스트 | 확인 내용 |
|---|---|
| SP_RESERVE 성공 | `resultCode == 0`, 새 예약번호, RESERVATION 행·RESERVATION_LOG 'INSERT' 생성 |
| SP_RESERVE 실패 | 시간 중복 -20004, 사용중지 -20009, 인원 초과 -20003, 영업시간 밖 -20001, 7일 초과 -20002 |
| SP_RESERVE 시간 규칙 | 14:10 입실, 45분 체류, 5시간 체류 → 모두 -20001 |
| STATUS CANCEL / CHECK_IN / CHECK_OUT | 상태 전이, ACTUAL_IN·ACTUAL_OUT 기록, 좌석 상태 변화(트리거), 본인 아님 -20008, 시간 밖 -20006 |
| STATUS EXPIRE | 15분 지난 '예약완료' → '노쇼', 퇴실예정이 지난 '이용중' → '이용완료'·좌석 '빈자리', 두 건 모두 LOG 'UPDATE' |
