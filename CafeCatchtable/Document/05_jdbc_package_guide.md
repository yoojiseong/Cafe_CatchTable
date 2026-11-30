# jdbc 패키지 안내

위치: `src/main/java/academic/cafecatchtable/jdbc/`

Oracle 저장 프로시저를 Java에서 **호출**하는 코드를 모아 둔 곳입니다.
프로시저 본체(검사·INSERT·UPDATE·SELECT)는 `Document/02_cafe_catchtable_db_build.sql` 로 DB에 만들어 두었고,
이 패키지는 그것을 실행시키고 결과를 받아 오는 일만 합니다.
트리거는 DB가 알아서 실행하므로 여기에 트리거를 부르는 코드는 없습니다.

DB 에는 **프로시저 2개**만 있습니다. 기능은 첫 번째 인자로 고릅니다.

| 프로시저 | 하는 일 | 첫 인자 값 |
|---|---|---|
| `SP_CATCHTABLE_COMMAND` | 데이터 변경 (안에서 COMMIT) | `CREATE` · `CANCEL` · `CHECK_IN` · `CHECK_OUT` · `OWNER_REGISTER` (+ `EXPIRE` 는 스케줄러 전용) |
| `SP_CATCHTABLE_QUERY` | 조회 전용 (커서 반환, COMMIT 없음) | `SLOTS` · `ZONE_STATS` · `OWNER_DAILY` · `OWNER_DETAIL` · `POPULAR_SEATS` |

---

## 1. 이름이 세 종류인 이유

이 폴더에는 **하는 일이 다른 파일**이 있습니다. 이름 끝이 그 역할을 나타냅니다.

| 이름 | 종류 | 하는 일 | 비유 |
|---|---|---|---|
| `~Caller` | class (일하는 클래스) | 프로시저를 **호출**한다. `{call SP_...}` 실행 → OUT 값 꺼내기 | 주문하러 가는 사람 |
| `~Result`, `~Row` | record (데이터 그릇) | 프로시저가 **돌려준 값**을 담아 서비스로 넘긴다. 로직 없음 | 받아 온 영수증·물건 |
| `CatchtableProcedure` | 도우미 (패키지 안에서만 사용) | 두 프로시저의 호출 문장과 **인자 순서**를 한곳에 모아 둠 | 주문서 양식 |

그릇 쪽은 프로시저가 값을 **어떻게 돌려주느냐**에 따라 다시 둘로 나뉩니다.

| 이름 끝 | 프로시저가 돌려주는 방식 | 개수 | 예 |
|---|---|---|---|
| `~Result` | **OUT 파라미터** 여러 개 (숫자·문자 값) | 호출 1번에 1개 | `CreateReservationResult` = p_out_id + p_result_code |
| `~Row` | **커서(SYS_REFCURSOR)** 의 한 행 | 호출 1번에 여러 개 (`List<~Row>`) | `SlotRow` = 시간대 커서 한 줄 |

```
서비스 ──호출──▶ ~Caller ──CatchtableProcedure.bindXxx──▶ {call SP_CATCHTABLE_*} ──▶ Oracle
서비스 ◀─────── ~Result / List<~Row> ◀──────────────────── OUT 값 / 커서
```

> 취소·체크인·퇴실·점주 등록처럼 결과 코드 숫자 하나면 그릇을 따로 만들지 않고 `int` 로 돌려줍니다.
> 점주 조회(`OwnerProcedureCaller`)는 화면 응답과 모양이 같아서 그릇을 새로 만들지 않고 `dto/OwnerDto` 의 응답 record 에 바로 담습니다.

---

## 2. 파일별 설명

### Caller (프로시저 호출 클래스)

| 파일 · 메서드 | 호출 | 쓰는 API | 돌려주는 것 |
|---|---|---|---|
| `ReservationProcedureCaller.createReservation` | `SP_CATCHTABLE_COMMAND('CREATE')` | R-01 예약 생성 | `CreateReservationResult` |
| `ReservationProcedureCaller.cancelReservation` | `SP_CATCHTABLE_COMMAND('CANCEL')` | R-04 예약 취소 | `int` 결과 코드 |
| `ReservationProcedureCaller.checkIn` | `SP_CATCHTABLE_COMMAND('CHECK_IN')` | R-05 체크인 | `int` 결과 코드 |
| `ReservationProcedureCaller.checkOut` | `SP_CATCHTABLE_COMMAND('CHECK_OUT')` | R-06 퇴실 | `int` 결과 코드 |
| `OwnerProcedureCaller.registerOwner` | `SP_CATCHTABLE_COMMAND('OWNER_REGISTER')` | A-06 점주 신청 | `int` 결과 코드 (-20011 중복) |
| `SlotProcedureCaller.getAvailableSlots` | `SP_CATCHTABLE_QUERY('SLOTS')` | C-04 예약 가능 시간대 (30분) | `List<SlotRow>` |
| `StatsProcedureCaller.getZoneStats` | `SP_CATCHTABLE_QUERY('ZONE_STATS')` | O-12 구역 통계 | `List<ZoneStatRow>` |
| `OwnerProcedureCaller.findDailyReservations` | `SP_CATCHTABLE_QUERY('OWNER_DAILY')` | O-10 일일 예약 | `List<OwnerReservationResponse>` |
| `OwnerProcedureCaller.findReservationWithOwner` | `SP_CATCHTABLE_QUERY('OWNER_DETAIL')` | O-11 예약자 상세 | `Optional<OwnedReservation>` |
| `OwnerProcedureCaller.findTopSeats` | `SP_CATCHTABLE_QUERY('POPULAR_SEATS')` | O-12 인기 좌석 TOP 3 | `List<PopularSeat>` |

- `SP_CATCHTABLE_COMMAND('EXPIRE')`(노쇼·자동 퇴실)는 DB 스케줄러 `JOB_EXPIRE_NOSHOW` 가 5분마다 실행하므로 Java 에서 부르지 않습니다.
- 각 메서드 위 주석에 쓰는 인자, 프로시저 검사 순서, 함께 실행되는 트리거(`TRG_RESERVATION`)가 적혀 있습니다.
- `OwnerProcedureCaller.OwnedReservation` 은 예약 정보 + 그 카페의 점주 ID 를 묶은 record 입니다. 서비스가 "내 카페 예약인지" 검사(아니면 403)하는 데 씁니다.
- 결과 코드 `-20011` 은 점주 등록 전용이라 `ErrorCode` 공통 매핑에 없고, `AuthServiceImpl.applyOwner` 가 `DUPLICATE_BUSINESS_NUM` 으로 바꿉니다.

### Result / Row (결과 그릇 record)

| 파일 | 담는 값 | 출처 |
|---|---|---|
| `CreateReservationResult` | `reservationId` (실패 시 null), `resultCode` (성공 0, 실패 -20001 ~ -20010) | COMMAND 의 OUT 9 `p_out_id`, OUT 10 `p_result_code` |
| `SlotRow` | `seatId`, `seatNum`, `zoneName`, `slotStart`, `available` | QUERY `SLOTS` 커서 한 행 |
| `ZoneStatRow` | `zoneName`, `resvCount`, `avgStayMin`, `occupancyRate`(%), `turnover`, `noshowRate`(%) | QUERY `ZONE_STATS` 커서 한 행 |

### CatchtableProcedure (호출 도우미)

| 상수·메서드 | 내용 |
|---|---|
| `COMMAND_SQL` | `{call SP_CATCHTABLE_COMMAND(?×10)}` — 1 action, 2 member_id, 3 reservation_id, 4 seat_id, 5 start_dt, 6 end_dt, 7 visitor_count, 8 business_num, OUT 9 out_id, OUT 10 result_code |
| `QUERY_SQL` | `{call SP_CATCHTABLE_QUERY(?×7)}` — 1 query, 2 cafe_id, 3 reservation_id, 4 from, 5 to, 6 visitor_count, OUT 7 cursor |
| `bindCommand(...)` / `bindQuery(...)` | 인자를 순서대로 넣고 OUT 을 등록. **쓰지 않는 인자는 `null` 로 넘기면 `setNull`** 처리 |
| `cursor(cs)` | 실행 후 OUT 7 커서를 `ResultSet` 으로 꺼냄 |

---

## 3. 새 기능을 호출하는 방법

`ReservationProcedureCaller.createReservation()` 이 기준 예시입니다. 규칙은 하나입니다.

- **JDBC 코드는 Caller 메서드 안에**, 결과 record(`~Result`, `~Row`)는 **값만** 담는다.

```java
// 데이터 변경 (프로시저가 COMMIT) — dataSource.getConnection() 사용
try (Connection con = dataSource.getConnection();
     CallableStatement cs = con.prepareCall(COMMAND_SQL)) {
    bindCommand(cs, CANCEL, memberId, reservationId, null, null, null, null, null);
    cs.execute();
    return cs.getInt(COMMAND_RESULT_CODE);
} catch (SQLException e) {
    throw new RuntimeException("SP_CATCHTABLE_COMMAND(CANCEL) 호출 실패", e);   // 접속 오류 등 → 500
}

// 조회 (COMMIT 없음) — 커서 읽기
bindQuery(cs, SLOTS, cafeId, null, date.atStartOfDay(), null, visitorCount);
cs.execute();
try (ResultSet rs = cursor(cs)) { while (rs.next()) { ... } }
```

- 상태를 바꾸는 동작은 프로시저 안에서 직접 COMMIT 하므로 autoCommit 기본값 그대로 쓰고, 서비스에 `@Transactional` 을 걸지 않습니다.
- 결과 코드 규칙 위반(-20001 ~ -20011)은 예외가 아니라 OUT 값으로 오므로 그대로 return 하면 서비스가 HTTP 오류로 바꿉니다.
- 프로시저에 새 기능을 넣을 때는 02 스크립트의 내부 프로시저(`do_xxx` / `q_xxx`)와 `CASE` 분기를 추가하고, `CatchtableProcedure` 에 action 상수를 추가합니다.

---

## 4. 다른 폴더와의 차이

| 폴더 | 내용 | DB 접근 방식 |
|---|---|---|
| `repository/` | 회원·카페·구역·좌석 등 단순 저장·조회 | JPA (SQL 을 Spring 이 생성) |
| `jdbc/` | 저장 프로시저 호출 | JDBC `CallableStatement` (`{call SP_CATCHTABLE_*}`) |
| `dto/` | 화면(API) 요청·응답 모양 | DB 접근 없음 |

## 5. 테스트

- `src/test/java/.../jdbc/ProcedureCallerContractTest` : Caller 가 실제 프로시저를 불러 결과 코드·커서를 제대로 받는지 검증합니다
  (30분 슬롯, 예약 시간 규칙, 취소 시 좌석 상태 유지, 사용중지 좌석의 기존 예약 취소, 자동 퇴실, 점주 등록 포함).
- 프로시저가 직접 COMMIT 하므로 이 테스트는 `zzc` 로 시작하는 전용 데이터를 만들었다가 끝나면 지웁니다.
- API 통합 테스트(`IntegrationTest` 하위)는 롤백 방식이라, COMMIT 하는 호출(예약 3개 Caller, `registerOwner`)은 Mock/스텁으로 대신합니다.
