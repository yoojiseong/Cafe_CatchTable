# 2. CallableStatement — 웹의 JDBC 프로그램에서 저장 프로시저를 실행하고 결과를 확인하는 사례

> 카페 캐치테이블 (Spring Boot 4.1 · Oracle 18c XE)
> 프로시저 정의: `Document/02_cafe_catchtable_db_build.sql` 3-1, 3-2

---

## 2.1 미리 만들어 둔 저장 프로시저

| 프로시저 | 역할 | 파라미터 | 결과를 돌려주는 방법 |
|---|---|---|---|
| `SP_CATCHTABLE_COMMAND` | 데이터를 바꾸는 모든 동작. 검사 → DML → COMMIT 을 프로시저 안에서 처리 | IN `p_action` 외 7개, **OUT `p_out_id`, OUT `p_result_code`** | OUT 파라미터 (0 = 성공, -20001~-20011 = 실패 사유) |
| `SP_CATCHTABLE_QUERY` | 조회 전용 (COMMIT 없음) | IN `p_query` 외 5개, **OUT `p_cursor`** | `SYS_REFCURSOR` (JDBC에서는 `ResultSet`) |

```sql
CREATE OR REPLACE PROCEDURE SP_CATCHTABLE_COMMAND (
    p_action         IN  VARCHAR2,      -- CREATE | CANCEL | CHECK_IN | CHECK_OUT | EXPIRE | OWNER_REGISTER
    p_member_id      IN  MEMBER.MEMBER_ID%TYPE           DEFAULT NULL,
    p_reservation_id IN  RESERVATION.RESERVATION_ID%TYPE DEFAULT NULL,
    p_seat_id        IN  SEAT.SEAT_ID%TYPE               DEFAULT NULL,
    p_start_dt       IN  DATE                            DEFAULT NULL,
    p_end_dt         IN  DATE                            DEFAULT NULL,
    p_visitor_count  IN  NUMBER                          DEFAULT NULL,
    p_business_num   IN  OWNER.BUSINESS_NUM%TYPE         DEFAULT NULL,
    p_out_id         OUT NUMBER,        -- CREATE 성공 시 새 예약번호
    p_result_code    OUT NUMBER         -- 0 성공, 음수 = 오류 코드
);

CREATE OR REPLACE PROCEDURE SP_CATCHTABLE_QUERY (
    p_query          IN  VARCHAR2,      -- SLOTS | ZONE_STATS | OWNER_DAILY | OWNER_DETAIL | POPULAR_SEATS
    p_cafe_id        IN  CAFE.CAFE_ID%TYPE               DEFAULT NULL,
    p_reservation_id IN  RESERVATION.RESERVATION_ID%TYPE DEFAULT NULL,
    p_from           IN  DATE                            DEFAULT NULL,
    p_to             IN  DATE                            DEFAULT NULL,
    p_visitor_count  IN  NUMBER                          DEFAULT NULL,
    p_cursor         OUT SYS_REFCURSOR
);
```

**저장 프로시저를 쓴 이유**
- 예약 생성은 "좌석·회원 행 잠금 → 7가지 규칙 검사 → INSERT → COMMIT" 이 **한 트랜잭션 안에서 원자적으로** 일어나야 한다. 프로시저로 만들면 웹 서버가 여러 대여도 같은 좌석에 대한 동시 예약이 DB에서 직렬화된다.
- 노쇼 처리는 웹이 아니라 DBMS_SCHEDULER가 같은 프로시저(`EXPIRE`)를 실행한다. 규칙이 DB 한곳에 모인다.

---

## 2.2 웹 → JDBC → 프로시저 호출 흐름

```
[reserve.html] 예약하기 클릭
   │ fetch POST /api/reservations  {"seatId":12,"startDt":"2026-12-03T14:00","stayMinutes":120,"visitorCount":2}
   ▼
ReservationApiController.create          ← 세션에서 회원 ID를 꺼낸다 (요청 본문에서 받지 않음)
   ▼
ReservationServiceImpl.create            ← Bean Validation 통과 후 endDt = startDt + 120분 계산
   ▼
ReservationProcedureCaller.createReservation
   │ con.prepareCall("{call SP_CATCHTABLE_COMMAND(?,?,?,?,?,?,?,?,?,?)}")
   │ IN 바인딩 → registerOutParameter(9, 10) → execute()
   ▼
Oracle SP_CATCHTABLE_COMMAND('CREATE')   ← 검사 + INSERT (+ 트리거 TRG_RESERVATION) + COMMIT
   │ OUT p_out_id = 1234, p_result_code = 0
   ▼
cs.getLong(9), cs.getInt(10)  →  CreateReservationResult(1234, 0)
   ▼
ApiException.throwIfFailed(0) 통과 → 예약 1234 를 다시 조회해 201 Created 응답
```

---

## 2.3 사례 ① 예약 생성 — OUT 파라미터로 결과 확인

### Java 코드

```java
// jdbc/CatchtableProcedure.java
static final String COMMAND_SQL = "{call SP_CATCHTABLE_COMMAND(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)}";
static final int COMMAND_OUT_ID = 9;
static final int COMMAND_RESULT_CODE = 10;

static void bindCommand(CallableStatement cs, String action, String memberId, Long reservationId,
                        Long seatId, LocalDateTime startDt, LocalDateTime endDt,
                        Integer visitorCount, String businessNum) throws SQLException {
    cs.setString(1, action);
    setString(cs, 2, memberId);       // 값이 null 이면 cs.setNull(i, Types.xxx)
    setLong(cs, 3, reservationId);
    setLong(cs, 4, seatId);
    setTimestamp(cs, 5, startDt);
    setTimestamp(cs, 6, endDt);
    setInt(cs, 7, visitorCount);
    setString(cs, 8, businessNum);
    cs.registerOutParameter(COMMAND_OUT_ID, Types.NUMERIC);      // OUT 등록
    cs.registerOutParameter(COMMAND_RESULT_CODE, Types.INTEGER);
}
```

```java
// jdbc/ReservationProcedureCaller.java
public CreateReservationResult createReservation(String memberId, Long seatId,
                                                 LocalDateTime startDt, LocalDateTime endDt, int visitorCount) {
    try (Connection con = dataSource.getConnection();
         CallableStatement cs = con.prepareCall(COMMAND_SQL)) {

        bindCommand(cs, CREATE, memberId, null, seatId, startDt, endDt, visitorCount, null);
        cs.execute();

        long id = cs.getLong(COMMAND_OUT_ID);
        Long reservationId = cs.wasNull() ? null : id;      // 실패하면 프로시저가 NULL 을 돌려준다
        return new CreateReservationResult(reservationId, cs.getInt(COMMAND_RESULT_CODE));

    } catch (SQLException e) {
        throw new RuntimeException("SP_CATCHTABLE_COMMAND(CREATE) 호출 실패", e);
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

### 프로시저 안의 검사 순서 (CREATE)

```sql
SELECT SEAT_ID INTO v_locked_seat FROM SEAT WHERE SEAT_ID = p_seat_id FOR UPDATE;          -- 좌석 행 잠금
SELECT MEMBER_ID INTO v_member_check FROM MEMBER WHERE MEMBER_ID = p_member_id FOR UPDATE; -- 회원 행 잠금
IF v_seat_status = '사용중지'                              THEN fail(-20009); RETURN; END IF;
IF p_start_dt <= SYSDATE OR p_start_dt > SYSDATE + 7      THEN fail(-20002); RETURN; END IF;
IF p_visitor_count > v_capacity                           THEN fail(-20003); RETURN; END IF;
-- 영업 요일 / 영업 시간 / 입실 HH:00·HH:30, 30분 단위, 최대 240분     → -20001
-- 같은 좌석 시간 겹침 (p_start_dt < END_DT AND p_end_dt > START_DT)   → -20004
-- 같은 회원 시간 겹침                                                  → -20005
PKG_RESV_DML.G_ALLOWED := TRUE;
INSERT INTO RESERVATION (...) VALUES (..., '예약완료', SYSDATE) RETURNING RESERVATION_ID INTO p_out_id;
PKG_RESV_DML.G_ALLOWED := FALSE;
COMMIT;
```

`fail(code)` 는 `p_result_code := code; ROLLBACK;` 이다. 검사에 걸리면 예외를 던지지 않고 **결과 코드만 돌려준다.** 그래서 Java는 정상적인 규칙 위반을 `SQLException` 이 아니라 OUT 값으로 받는다.

### 결과 확인

| 상황 | OUT p_out_id | OUT p_result_code | 웹 응답 |
|---|---|---|---|
| 정상 | 새 예약번호 | 0 | **201** + 예약 정보 |
| 이미 예약된 시간 | NULL | -20004 | **409** `{"code":"RESV_TIME_CONFLICT","dbCode":-20004,"message":"이미 예약된 시간입니다"}` |
| 적정인원 초과 | NULL | -20003 | **422** `OVER_CAPACITY` |
| 영업시간 밖 / 14:10 입실 | NULL | -20001 | **422** `OUT_OF_BUSINESS_HOURS` |
| 8일 뒤 | NULL | -20002 | **422** `OUT_OF_BOOKING_RANGE` |
| 사용중지 좌석 | NULL | -20009 | **422** `SEAT_DISABLED` |

화면(`reserve.html`)은 응답의 `message` 를 그대로 보여 준다. 성공하면 내 예약 화면으로 이동한다.

---

## 2.4 사례 ② 체크인·취소·퇴실 — 같은 프로시저, 다른 동작

```java
public int checkIn(Long reservationId, String memberId)           { return command(CHECK_IN,  reservationId, memberId); }
public int cancelReservation(Long reservationId, String memberId) { return command(CANCEL,    reservationId, memberId); }
public int checkOut(Long reservationId, String memberId)          { return command(CHECK_OUT, reservationId, memberId); }

private int command(String action, Long reservationId, String memberId) {
    try (Connection con = dataSource.getConnection();
         CallableStatement cs = con.prepareCall(COMMAND_SQL)) {
        bindCommand(cs, action, memberId, reservationId, null, null, null, null, null);  // 안 쓰는 인자는 NULL
        cs.execute();
        return cs.getInt(COMMAND_RESULT_CODE);
    } catch (SQLException e) {
        throw new RuntimeException("SP_CATCHTABLE_COMMAND(" + action + ") 호출 실패", e);
    }
}
```

```java
// 서비스: 결과 코드를 확인하고, 프로시저가 COMMIT 한 최신 상태를 다시 읽어 응답
public StatusResponse checkIn(String memberId, Long reservationId) {
    ensureExists(reservationId);                                              // 없으면 404
    ApiException.throwIfFailed(procedureCaller.checkIn(reservationId, memberId));
    return statusOf(reservationId);   // {"reservationId":..,"status":"이용중","actualIn":"...","actualOut":null}
}
```

| 동작 | 프로시저 검사 | 성공 시 변경 | 실패 코드 |
|---|---|---|---|
| CANCEL | 본인, '예약완료', 입실 전 | STATUS='예약취소' | -20008, -20007 |
| CHECK_IN | 본인, '예약완료', 입실예정 10분 전 ~ 15분 후 | ACTUAL_IN=SYSDATE, STATUS='이용중' | -20008, -20007, **-20006** |
| CHECK_OUT | 본인, '이용중' | ACTUAL_OUT=SYSDATE, STATUS='이용완료' | -20008, -20007 |

예) 입실 30분 전에 체크인 버튼을 누르면 → `p_result_code = -20006` → **422** "입실 10분 전부터 15분 후까지 체크인할 수 있습니다".

---

## 2.5 사례 ③ 점주 신청 — 프로시저 하나로 두 테이블을 바꾸기

```java
// OwnerProcedureCaller.registerOwner
try (Connection con = dataSource.getConnection();
     CallableStatement cs = con.prepareCall(COMMAND_SQL)) {
    bindCommand(cs, OWNER_REGISTER, memberId, null, null, null, null, null, businessNum);
    cs.execute();
    return cs.getInt(COMMAND_RESULT_CODE);
}
```

```sql
-- 프로시저 안 (OWNER_REGISTER)
INSERT INTO OWNER (OWNER_ID, BUSINESS_NUM) VALUES (p_member_id, p_business_num);
UPDATE MEMBER SET ROLE = 'OWNER' WHERE MEMBER_ID = p_member_id;
COMMIT;
EXCEPTION WHEN DUP_VAL_ON_INDEX THEN fail(-20011);   -- 이미 점주 / 사업자번호 중복
```

```java
// AuthServiceImpl.applyOwner — 결과 확인 후 바뀐 ROLE 을 DB 에서 다시 읽어 세션 갱신
int resultCode = ownerProcedureCaller.registerOwner(memberId, req.businessNum());
if (resultCode == OwnerProcedureCaller.DUPLICATE_OWNER) throw new ApiException(ErrorCode.DUPLICATE_BUSINESS_NUM); // 409
ApiException.throwIfFailed(resultCode);
String role = memberRepository.findRoleById(memberId).orElseThrow(...);   // 'OWNER'
```

결과: 응답 `{"memberId":"...","businessNum":"...","role":"OWNER"}`. 세션의 role도 바뀌어 바로 점주 메뉴를 쓸 수 있다.

---

## 2.6 사례 ④ 조회 프로시저 — REF CURSOR 결과를 ResultSet으로 확인

```java
// jdbc/SlotProcedureCaller.java — 예약 화면의 30분 시간표
static final String QUERY_SQL = "{call SP_CATCHTABLE_QUERY(?, ?, ?, ?, ?, ?, ?)}";

public List<SlotRow> getAvailableSlots(Long cafeId, LocalDate date, int visitorCount) {
    try (Connection con = dataSource.getConnection();
         CallableStatement cs = con.prepareCall(QUERY_SQL)) {

        bindQuery(cs, SLOTS, cafeId, null, date.atStartOfDay(), null, visitorCount);
        // 내부: cs.registerOutParameter(7, Types.REF_CURSOR);
        cs.execute();

        List<SlotRow> list = new ArrayList<>();
        try (ResultSet rs = cs.getObject(7, ResultSet.class)) {           // 커서 → ResultSet
            while (rs.next()) {
                list.add(new SlotRow(
                        rs.getLong("SEAT_ID"),
                        rs.getString("SEAT_NUM"),
                        rs.getString("ZONE_NAME"),
                        rs.getTimestamp("SLOT_START").toLocalDateTime(),
                        "Y".equals(rs.getString("AVAILABLE"))));
            }
        }
        return list;
    } catch (SQLException e) {
        throw new RuntimeException("SP_CATCHTABLE_QUERY(SLOTS) 호출 실패", e);
    }
}
```

| p_query | 화면 | 커서 열 | 확인하는 결과 |
|---|---|---|---|
| `SLOTS` | 예약 시간표 (C-04) | SEAT_ID, SEAT_NUM, ZONE_NAME, SLOT_START, AVAILABLE | 좌석 × 30분 칸마다 Y/N |
| `OWNER_DAILY` | 점주 일일 타임라인 (O-10) | 예약 정보 + 예약자 이름·전화 | 그날과 겹치는 모든 예약 |
| `OWNER_DETAIL` | 예약자 상세 (O-11) | 위 + OWNER_ID | 본인 카페가 아니면 403 |
| `ZONE_STATS` | 구역 통계 (O-12) | ZONE_NAME, RESV_COUNT, AVG_STAY_MIN, OCCUPANCY_RATE, TURNOVER, NOSHOW_RATE | 구역별 운영 지표 |
| `POPULAR_SEATS` | 인기 좌석 (O-12) | SEAT_ID, SEAT_NUM, ZONE_NAME, RESV_COUNT | 예약 수 TOP 3 |

`ZONE_STATS` 의 평균 이용 시간은 완료된 이용이 없으면 NULL이다. 그래서 `rs.getObject("AVG_STAY_MIN", Double.class)` 로 받아 NULL을 그대로 살린다(`getDouble` 은 0을 돌려준다).

---

## 2.7 DB에서 직접 확인하는 방법 (SQL Developer)

웹을 거치지 않고 같은 프로시저를 실행해 결과를 확인할 수 있다.

```sql
SET SERVEROUTPUT ON
DECLARE
    v_id NUMBER;
    v_rc NUMBER;
BEGIN
    SP_CATCHTABLE_COMMAND(
        p_action        => 'CREATE',
        p_member_id     => 'user1',
        p_seat_id       => 1,
        p_start_dt      => TRUNC(SYSDATE) + 1 + 14/24,     -- 내일 14:00
        p_end_dt        => TRUNC(SYSDATE) + 1 + 16/24,     -- 내일 16:00
        p_visitor_count => 2,
        p_out_id        => v_id,
        p_result_code   => v_rc);
    DBMS_OUTPUT.PUT_LINE('result_code=' || v_rc || ', reservation_id=' || v_id);
END;
/
-- 같은 블록을 한 번 더 실행하면 같은 좌석·시간이므로 result_code=-20004, reservation_id= (NULL)

VARIABLE rc REFCURSOR
EXEC SP_CATCHTABLE_QUERY(p_query => 'POPULAR_SEATS', p_cafe_id => 1, p_from => TRUNC(SYSDATE) - 30, p_to => TRUNC(SYSDATE) + 1, p_cursor => :rc);
PRINT rc
```

(회원 ID·좌석 ID는 더미 데이터에 있는 값으로 바꿔 실행한다. 프로시저가 COMMIT 하므로 테스트 뒤에는 그 예약을 취소하거나 03 더미 스크립트를 다시 실행한다.)

---

## 2.8 자동 테스트로 확인

`src/test/java/academic/cafecatchtable/jdbc/ProcedureCallerContractTest.java` 는 실제 Oracle에 대해 Caller를 호출하고 결과를 확인한다(14개 모두 통과).

| 테스트 | 확인 내용 |
|---|---|
| CREATE 성공 | `resultCode == 0`, 새 예약번호, RESERVATION 행·RESERVATION_LOG 'INSERT' 생성 |
| CREATE 실패 | 시간 중복 -20004, 사용중지 -20009, 인원 초과 -20003, 영업시간 밖 -20001, 7일 초과 -20002 |
| CREATE 시간 규칙 | 14:10 입실, 45분 체류, 5시간 체류 → 모두 -20001 |
| CANCEL / CHECK_IN / CHECK_OUT | 상태 전이, ACTUAL_IN·ACTUAL_OUT 기록, 좌석 상태 변화(트리거) |
| EXPIRE | 15분 지난 '예약완료' → '노쇼', 퇴실예정이 지난 '이용중' → '이용완료' |
| OWNER_REGISTER | 성공 시 ROLE='OWNER', 중복이면 -20011 |
| SLOTS | 09:00~22:00 카페에서 좌석당 26칸, 30분 간격 |
| ZONE_STATS · OWNER_DAILY · OWNER_DETAIL · POPULAR_SEATS | 커서 열 이름과 값 |
