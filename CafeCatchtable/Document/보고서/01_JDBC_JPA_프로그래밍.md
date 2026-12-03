# 1. JDBC · JPA를 사용한 프로그래밍 기능

> 카페 캐치테이블 (Spring Boot 4.1 · Java 17 · Oracle 18c XE · HTML/JS)

---

## 1.1 데이터 접근 방식 개요

이 시스템은 데이터 접근을 **JPA**와 **JDBC** 두 가지로 나누어 사용한다. 기준은 "누가 데이터 규칙을 책임지는가"이다.

| 구분 | 사용 기술 | 담당하는 기능 | 선택 이유 |
|---|---|---|---|
| **JPA** (Spring Data JPA + Hibernate) | `@Entity`, `JpaRepository`, JPQL | 회원가입·로그인, 카페·구역·좌석 등록/수정/삭제, 카페·좌석 검색, 내 예약 목록 | 단순 CRUD와 조인 조회가 대부분이라 SQL을 반복해서 쓰지 않아도 된다. 엔티티 변경 감지로 UPDATE가 자동으로 만들어진다 |
| **JDBC** (`DataSource`, `CallableStatement`, `JdbcTemplate`) | `{call SP_CATCHTABLE_COMMAND(...)}`, `{call SP_CATCHTABLE_QUERY(...)}`, `SELECT SYSDATE FROM DUAL` | 예약 생성·취소·체크인·퇴실, 점주 등록, 예약 가능 슬롯, 점주 예약 조회, 구역 통계, 인기 좌석, DB 시각 | 동시성 잠금, 시간 규칙, 상태 전이 같은 핵심 규칙을 **DB 저장 프로시저**가 책임지게 했다. 프로시저 호출과 OUT 파라미터·REF CURSOR 처리는 JDBC로 직접 다루는 편이 명확하다 |

```
브라우저(HTML/JS, fetch)
   │  REST API (/api/...)
   ▼
Controller ── Service ──┬── Repository (JPA) ──────── Hibernate ── PreparedStatement ──┐
                        │                                                              │
                        ├── ProcedureCaller (JDBC) ── CallableStatement ───────────────┤──► Oracle
                        │                                                              │     (프로시저 2개·트리거 2개)
                        └── DbClock (JdbcTemplate) ── Statement ───────────────────────┘
```

| 패키지 | 내용 |
|---|---|
| `domain` | JPA 엔티티 6개: `Member`, `Owner`, `Cafe`, `Zone`, `Seat`, `Reservation` |
| `repository` | `JpaRepository` 6개 |
| `jdbc` | 순수 JDBC 호출 클래스: `CatchtableProcedure`(공통), `ReservationProcedureCaller`, `SlotProcedureCaller`, `StatsProcedureCaller`, `OwnerProcedureCaller` |
| `service` / `serviceimpl` | 업무 규칙. JPA와 JDBC 중 필요한 것을 골라 호출한다 |

### 연결 설정 (`application.properties`)

```properties
spring.datasource.url=${DB_URL:jdbc:oracle:thin:@localhost:1521:xe}
spring.datasource.username=${DB_USERNAME:CAFE_CATCHTABLE}
spring.datasource.password=${DB_PASSWORD:1234}
spring.datasource.driver-class-name=oracle.jdbc.OracleDriver
spring.jpa.hibernate.ddl-auto=none      # 테이블은 SQL 스크립트(01·02)로 만들고, JPA는 만들지 않는다
spring.jpa.open-in-view=false
```

- JPA와 JDBC는 **같은 커넥션 풀(HikariCP `DataSource`)**을 쓴다.
- `ddl-auto=none`: 스키마·제약조건·트리거·프로시저는 모두 DB 스크립트가 관리한다. JPA는 이미 있는 테이블에 매핑만 한다.

---

## 1.2 JPA 프로그래밍

### (1) 엔티티 매핑

```java
@Entity
@Table(name = "CAFE")
public class Cafe {
    @Id
    @GeneratedValue(strategy = GenerationType.IDENTITY)   // Oracle IDENTITY 컬럼
    @Column(name = "CAFE_ID")
    private Long cafeId;

    @Column(name = "OWNER_ID", nullable = false)  private String ownerId;
    @Column(name = "CAFE_NAME", nullable = false) private String cafeName;
    @Column(name = "ADDRESS", nullable = false)   private String address;
    @Column(name = "START_TIME", nullable = false) private String startTime;  // 'HH24:MI'
    @Column(name = "END_TIME", nullable = false)   private String endTime;
    @Column(name = "OPERATING_DAYS", nullable = false) private String operatingDays; // 'Mon,Tue,...'

    public void update(String cafeName, String address, String phone,
                       String startTime, String endTime, String operatingDays) { ... }
}
```

| 엔티티 | 테이블 | 특징 |
|---|---|---|
| `Member` | MEMBER | PK(아이디)를 직접 지정하므로 `Persistable` 로 새 엔티티임을 알려 `save()` 가 INSERT를 실행하게 한다 |
| `Owner` | OWNER | 위와 같음 (PK = 회원 ID) |
| `Cafe`, `Zone`, `Seat` | CAFE, ZONE, SEAT | `IDENTITY` 로 번호 자동 생성 |
| `Reservation` | RESERVATION | **`@Immutable` (읽기 전용)**. 예약 변경은 저장 프로시저로만 한다 |

`Reservation` 을 읽기 전용으로 둔 이유: RESERVATION 테이블은 트리거 `TRG_RESERVATION` 이 프로시저 밖의 INSERT/UPDATE를 막는다(3장 참고). JPA가 실수로 UPDATE를 만들지 않도록 엔티티에서부터 막았다.

### (2) Repository: 메서드 이름 쿼리와 JPQL

```java
public interface SeatRepository extends JpaRepository<Seat, Long> {

    // 메서드 이름으로 쿼리 생성 → SELECT COUNT(*) ... WHERE ZONE_ID = ? AND SEAT_NUM = ?
    boolean existsByZoneIdAndSeatNum(Long zoneId, String seatNum);

    // JPQL + DTO 생성자 표현식: 조건이 비어 있으면(null) 그 조건은 무시
    @Query("""
            select new academic.cafecatchtable.dto.CafeDto$SeatRow(
                       s.seatId, s.seatNum, z.zoneId, z.zoneName,
                       s.seatType, s.extraItem, s.capacity, s.status)
              from Seat s
              join Zone z on z.zoneId = s.zoneId
             where z.cafeId = :cafeId
               and (:zoneId is null or z.zoneId = :zoneId)
               and (:seatType is null or s.seatType = :seatType)
               and (:extraItem is null or s.extraItem like :extraItem)
               and (:visitors is null or s.capacity >= :visitors)
             order by z.zoneId, s.seatNum
            """)
    List<SeatRow> search(@Param("cafeId") Long cafeId, @Param("zoneId") Long zoneId,
                         @Param("seatType") String seatType, @Param("extraItem") String extraItemPattern,
                         @Param("visitors") Integer visitors);

    // 즉시 DELETE (flush 를 기다리지 않음) → 트리거 TRG_SEAT_DELETE_GUARD 가 바로 실행된다
    @Modifying(clearAutomatically = true, flushAutomatically = true)
    @Query("delete from Seat s where s.seatId = :seatId")
    int deleteNow(@Param("seatId") Long seatId);
}
```

`:파라미터` 는 Hibernate가 SQL로 바꿀 때 `?` 바인드 변수가 되어 **PreparedStatement**로 실행된다. 사용자 입력이 SQL 문자열에 직접 붙지 않으므로 SQL 인젝션이 생기지 않는다.

### (3) JPA로 구현한 기능

| 기능 (API) | 요구사항 | JPA 동작 | SQL 종류 |
|---|---|---|---|
| 회원가입 (A-01) | FR-01 | `existsById` → `saveAndFlush(Member.newUser(...))`, 비밀번호는 BCrypt로 암호화 | SELECT, INSERT |
| 아이디 중복 확인 (A-02) | FR-01 | `existsById` | SELECT |
| 로그인·내 정보 (A-03, A-05) | FR-02 | `findById` 로 읽은 뒤 `passwordEncoder.matches` 로 확인 | SELECT |
| 점주 신청 사전 검사·권한 재조회 (A-06) | FR-03 | `existsById`, `existsByBusinessNum`, `findRoleById` (등록 자체는 프로시저) | SELECT |
| 카페 상세·내 카페 목록 (C-02, O-01) | FR-04 | `findById`, `findByOwnerIdOrderByCafeNameAsc`, `findByCafeIdOrderByZoneIdAsc` | SELECT |
| 카페 등록·수정 (O-02, O-03) | FR-04 | `save()` / 엔티티 `update()` 후 커밋 때 **변경 감지(dirty checking)** | INSERT, UPDATE |
| 구역 추가·이름 변경·삭제 (O-04~06) | FR-05 | `save`, `rename`, `deleteAllInZoneNow` + `deleteNow` | INSERT, UPDATE, DELETE |
| 좌석 등록·수정·사용중지·삭제 (O-07~09) | FR-06, FR-07 | `existsBy...` → `saveAndFlush`, `update`/`changeAvailability` → `flush`, `deleteNow` | SELECT, INSERT, UPDATE, DELETE |
| 카페 검색 (C-01) | FR-08 | JPQL `lower(...) like :kw` | SELECT |
| 좌석 조건 검색·현재 상태 (C-03) | FR-09, FR-10 | JPQL 조인 + DTO 생성자 표현식 | SELECT |
| 예약 생성 전 좌석 확인 (R-01) | FR-12 | `seatRepository.existsById` | SELECT |
| 내 예약 목록·상세, 상태 재조회 (R-02~R-06) | FR-19 | JPQL 4개 테이블 조인, `existsById`, `findById` | SELECT |

아래는 각 기능에서 **Hibernate가 실제로 만들어 실행한 SQL**이다. `spring.jpa.show-sql=true` 로 API 통합 테스트를 실행해 로그에서 옮겼다. `?` 는 PreparedStatement 바인드 변수이고, `c1_0` 같은 별칭은 Hibernate가 붙인 것이다.

#### ① 회원 (MEMBER) — 회원가입·아이디 확인·로그인

```sql
-- existsById(memberId) : 아이디 중복 확인 (A-01, A-02)
select count(*) from member m1_0 where m1_0.member_id=?

-- saveAndFlush(Member.newUser(...)) : 회원가입 (A-01)
insert into member (name, password, phone, role, member_id) values (?, ?, ?, ?, ?)
--   바인드: '새회원', '$2a$10$...(BCrypt)', '010-3333-4444', 'USER', 'zznew01'

-- findById(memberId) : 로그인·내 정보 (A-03, A-05)
select m1_0.member_id, m1_0.name, m1_0.password, m1_0.phone, m1_0.role
  from member m1_0
 where m1_0.member_id=?

-- findRoleById(memberId) : 점주 등록 프로시저 실행 뒤 바뀐 ROLE 다시 읽기 (A-06)
select m1_0.role from member m1_0 where m1_0.member_id=?
```

#### ② 점주 (OWNER) — 점주 신청 사전 검사

```sql
-- existsById(memberId) : 이미 점주인지 (409 ALREADY_OWNER)
select count(*) from owner o1_0 where o1_0.owner_id=?

-- existsByBusinessNum(businessNum) : 사업자등록번호 중복 (409 DUPLICATE_BUSINESS_NUM)
select o1_0.owner_id from owner o1_0 where o1_0.business_num=? fetch first ? rows only
```

`existsBy...` 메서드는 `fetch first ? rows only` (1행)로 바뀐다. 하나만 찾으면 바로 멈춘다.

#### ③ 카페 (CAFE) — 검색·상세·목록·등록·수정

```sql
-- search(keywordPattern) : 카페 검색 (C-01)
select c1_0.cafe_id, c1_0.address, c1_0.cafe_name, c1_0.end_time,
       c1_0.operating_days, c1_0.owner_id, c1_0.phone, c1_0.start_time
  from cafe c1_0
 where ? is null
    or lower(c1_0.cafe_name) like ?
    or lower(c1_0.address) like ?
 order by c1_0.cafe_name

-- findById(cafeId) : 카페 상세 (C-02), 점주 본인 카페 확인
select c1_0.cafe_id, c1_0.address, c1_0.cafe_name, c1_0.end_time,
       c1_0.operating_days, c1_0.owner_id, c1_0.phone, c1_0.start_time
  from cafe c1_0
 where c1_0.cafe_id=?

-- findByOwnerIdOrderByCafeNameAsc(ownerId) : 내 카페 목록 (O-01)
select c1_0.cafe_id, c1_0.address, c1_0.cafe_name, c1_0.end_time,
       c1_0.operating_days, c1_0.owner_id, c1_0.phone, c1_0.start_time
  from cafe c1_0
 where c1_0.owner_id=?
 order by c1_0.cafe_name

-- save(Cafe.create(...)) : 카페 등록 (O-02). CAFE_ID 는 IDENTITY 라 default
insert into cafe (address, cafe_name, end_time, operating_days, owner_id, phone, start_time, cafe_id)
values (?, ?, ?, ?, ?, ?, ?, default)

-- cafe.update(...) → 커밋 시 변경 감지 : 카페 수정 (O-03)
update cafe
   set address=?, cafe_name=?, end_time=?, operating_days=?, owner_id=?, phone=?, start_time=?
 where cafe_id=?
```

#### ④ 구역 (ZONE) — 목록·추가·이름 변경·삭제

```sql
-- findByCafeIdOrderByZoneIdAsc(cafeId) : 카페 상세의 구역 목록 (C-02)
select z1_0.zone_id, z1_0.cafe_id, z1_0.zone_name
  from zone z1_0
 where z1_0.cafe_id=?
 order by z1_0.zone_id

-- findById(zoneId) : 구역 → 카페 → 본인 확인
select z1_0.zone_id, z1_0.cafe_id, z1_0.zone_name from zone z1_0 where z1_0.zone_id=?

-- save(Zone.create(...)) : 구역 추가 (O-04)
insert into zone (cafe_id, zone_name, zone_id) values (?, ?, default)

-- zone.rename(...) → 변경 감지 : 구역 이름 변경 (O-05)
update zone set cafe_id=?, zone_name=? where zone_id=?

-- deleteAllInZoneNow(zoneId) + deleteNow(zoneId) : 구역 삭제 (O-06)
delete from seat s1_0 where s1_0.zone_id=?      -- → 트리거 TRG_SEAT_DELETE_GUARD
delete from zone z1_0 where z1_0.zone_id=?
```

※ 구역 이름 변경의 UPDATE는 테스트가 실패 경로(권한 없음·없는 구역)만 다뤄서 로그에 나오지 않았다. 위 문장은 카페·좌석 UPDATE와 같은 규칙으로 적은 것이다. 변경 감지 UPDATE는 매핑된 컬럼을 모두 SET 한다.

#### ⑤ 좌석 (SEAT) — 조건 검색·등록·수정·삭제

```sql
-- search(cafeId, zoneId, seatType, extraItem, visitors) : 조건별 좌석 검색 (C-03)
select s1_0.seat_id, s1_0.seat_num, z1_0.zone_id, z1_0.zone_name,
       s1_0.seat_type, s1_0.extra_item, s1_0.capacity, s1_0.status
  from seat s1_0
  join zone z1_0 on z1_0.zone_id=s1_0.zone_id
 where z1_0.cafe_id=?
   and (? is null or z1_0.zone_id=?)
   and (? is null or s1_0.seat_type=?)
   and (? is null or s1_0.extra_item like ?)
   and (? is null or s1_0.capacity>=?)
 order by z1_0.zone_id, s1_0.seat_num

-- findById(seatId) : 좌석 수정·삭제 전 조회 (O-08, O-09)
select s1_0.seat_id, s1_0.capacity, s1_0.extra_item, s1_0.seat_num,
       s1_0.seat_type, s1_0.status, s1_0.zone_id
  from seat s1_0
 where s1_0.seat_id=?

-- existsById(seatId) : 예약 생성 전 좌석 존재 확인 (R-01, 없으면 404)
select count(*) from seat s1_0 where s1_0.seat_id=?

-- existsByZoneIdAndSeatNum(zoneId, seatNum) : 등록 시 좌석번호 중복 (O-07)
select s1_0.seat_id from seat s1_0
 where s1_0.zone_id=? and s1_0.seat_num=?
 fetch first ? rows only

-- existsByZoneIdAndSeatNumAndSeatIdNot(zoneId, seatNum, seatId) : 수정 시 자기 자신 제외 중복 (O-08)
select s1_0.seat_id from seat s1_0
 where s1_0.zone_id=? and s1_0.seat_num=? and s1_0.seat_id<>?
 fetch first ? rows only

-- saveAndFlush(Seat.create(...)) : 좌석 등록 (O-07)
insert into seat (capacity, extra_item, seat_num, seat_type, status, zone_id, seat_id)
values (?, ?, ?, ?, ?, ?, default)

-- seat.update(...) / changeAvailability(...) → flush : 좌석 수정·사용중지 (O-08)
update seat
   set capacity=?, extra_item=?, seat_num=?, seat_type=?, status=?, zone_id=?
 where seat_id=?

-- deleteNow(seatId) : 좌석 삭제 (O-09)
delete from seat s1_0 where s1_0.seat_id=?       -- → 트리거 TRG_SEAT_DELETE_GUARD
```

#### ⑥ 예약 (RESERVATION) — 읽기 전용 조회

```sql
-- findSeatIdsReservedAt(seatIds, '예약완료', SYSDATE) : 지금 예약된 좌석 (C-03 현재 상태)
-- IN 목록의 ? 개수는 검색된 좌석 수만큼 늘어난다
select distinct r1_0.seat_id
  from reservation r1_0
 where r1_0.seat_id in (?, ?, ?, ?)
   and r1_0.status=?
   and r1_0.start_dt<=?
   and r1_0.end_dt>?

-- findRowsByMember(memberId) : 내 예약 전체 (R-02)
select r1_0.reservation_id, r1_0.member_id, c1_0.cafe_id, c1_0.cafe_name, z1_0.zone_name,
       s1_0.seat_id, s1_0.seat_num, r1_0.start_dt, r1_0.end_dt, r1_0.visitor_count,
       r1_0.status, r1_0.actual_in, r1_0.actual_out, r1_0.created_at
  from reservation r1_0
  join seat s1_0 on s1_0.seat_id=r1_0.seat_id
  join zone z1_0 on z1_0.zone_id=s1_0.zone_id
  join cafe c1_0 on c1_0.cafe_id=z1_0.cafe_id
 where r1_0.member_id=?
 order by r1_0.start_dt desc

-- findRowsByMemberAndStatusIn(memberId, ['예약완료','이용중']) : 진행 중 예약 (R-02 type=active)
select (위와 같은 14개 열)
  from reservation r1_0
  join seat s1_0 on s1_0.seat_id=r1_0.seat_id
  join zone z1_0 on z1_0.zone_id=s1_0.zone_id
  join cafe c1_0 on c1_0.cafe_id=z1_0.cafe_id
 where r1_0.member_id=?
   and r1_0.status in (?, ?)
 order by r1_0.start_dt desc

-- findRowsByMemberAndStatusNotIn(memberId, ['예약완료','이용중']) : 지난 예약 (R-02 type=past)
select (위와 같은 14개 열)
  from reservation r1_0
  join seat s1_0 on s1_0.seat_id=r1_0.seat_id
  join zone z1_0 on z1_0.zone_id=s1_0.zone_id
  join cafe c1_0 on c1_0.cafe_id=z1_0.cafe_id
 where r1_0.member_id=?
   and r1_0.status not in (?, ?)
 order by r1_0.start_dt desc

-- findRowById(reservationId) : 예약 생성 응답, 예약 상세 (R-01, R-03)
select (위와 같은 14개 열)
  from reservation r1_0
  join seat s1_0 on s1_0.seat_id=r1_0.seat_id
  join zone z1_0 on z1_0.zone_id=s1_0.zone_id
  join cafe c1_0 on c1_0.cafe_id=z1_0.cafe_id
 where r1_0.reservation_id=?

-- existsById(reservationId) : 취소·체크인·퇴실 전 존재 확인 (R-04~R-06, 없으면 404)
select count(*) from reservation r1_0 where r1_0.reservation_id=?

-- findById(reservationId) : 프로시저 COMMIT 뒤 최신 상태 다시 읽기 (R-04~R-06 응답)
select r1_0.reservation_id, r1_0.actual_in, r1_0.actual_out, r1_0.created_at, r1_0.end_dt,
       r1_0.member_id, r1_0.seat_id, r1_0.start_dt, r1_0.status, r1_0.visitor_count
  from reservation r1_0
 where r1_0.reservation_id=?
```

RESERVATION에는 JPA가 만드는 INSERT/UPDATE/DELETE가 없다. 예약 변경은 모두 저장 프로시저(1.3절)로 한다.

#### SQL 문장 수 요약

| 테이블 | SELECT | INSERT | UPDATE | DELETE |
|---|---|---|---|---|
| MEMBER | 3 | 1 | – | – |
| OWNER | 2 | – (프로시저) | – (프로시저) | – |
| CAFE | 3 | 1 | 1 | – |
| ZONE | 2 | 1 | 1 | 1 |
| SEAT | 5 | 1 | 1 | 2 (좌석 1개 / 구역 전체) |
| RESERVATION | 7 | – (프로시저) | – (프로시저) | – |

### (4) 예: 좌석 수정 — 변경 감지와 DB 제약 오류 처리

```java
@Transactional
public SeatResponse updateSeat(String ownerId, Long seatId, SeatRequest req) {
    Seat seat = seatRepository.findById(seatId).orElseThrow(() -> new ApiException(ErrorCode.NOT_FOUND));
    Zone zone = loadOwnedZone(ownerId, seat.getZoneId());          // 본인 카페인지 확인 (아니면 403)

    if (seatRepository.existsByZoneIdAndSeatNumAndSeatIdNot(seat.getZoneId(), seatNum, seatId)) {
        throw new ApiException(ErrorCode.DUPLICATE_SEAT_NUM);       // 409
    }
    seat.update(seatNum, req.seatType().trim(), req.capacity(), blankToNull(req.extraItem()));
    if (status != null) seat.changeAvailability(Status.SEAT_DISABLED.equals(status));   // '사용중지'

    try {
        seatRepository.flush();                                     // 여기서 UPDATE SEAT SET ... 실행
    } catch (DataIntegrityViolationException e) {                   // 동시에 같은 번호로 바꾼 경우 (UNIQUE 위반)
        throw new ApiException(ErrorCode.DUPLICATE_SEAT_NUM);
    }
    return toSeatResponse(seat, zone);
}
```

- `save()` 를 부르지 않아도 엔티티 필드를 바꾸면 커밋할 때 Hibernate가 UPDATE SQL을 만든다.
- 먼저 `exists...` 로 확인하고, 동시 요청은 DB의 UNIQUE 제약이 한 번 더 막는다(이중 방어).

---

## 1.3 JDBC 프로그래밍

### (1) 저장 프로시저 호출 — `CallableStatement`

데이터를 바꾸는 예약 기능은 모두 `SP_CATCHTABLE_COMMAND` 하나를 `p_action` 만 바꿔 호출한다.

```java
// jdbc/CatchtableProcedure.java — 호출 문장과 인자 순서를 한곳에서 관리
static final String COMMAND_SQL = "{call SP_CATCHTABLE_COMMAND(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)}";
static final int COMMAND_OUT_ID = 9;        // OUT p_out_id      (새 예약번호)
static final int COMMAND_RESULT_CODE = 10;  // OUT p_result_code (0 성공, -200xx 실패)

static void bindCommand(CallableStatement cs, String action, String memberId, Long reservationId,
                        Long seatId, LocalDateTime startDt, LocalDateTime endDt,
                        Integer visitorCount, String businessNum) throws SQLException {
    cs.setString(1, action);
    setString(cs, 2, memberId);          // null 이면 cs.setNull(2, Types.VARCHAR)
    setLong(cs, 3, reservationId);
    setLong(cs, 4, seatId);
    setTimestamp(cs, 5, startDt);        // LocalDateTime → java.sql.Timestamp → Oracle DATE
    setTimestamp(cs, 6, endDt);
    setInt(cs, 7, visitorCount);
    setString(cs, 8, businessNum);
    cs.registerOutParameter(COMMAND_OUT_ID, Types.NUMERIC);
    cs.registerOutParameter(COMMAND_RESULT_CODE, Types.INTEGER);
}
```

```java
// jdbc/ReservationProcedureCaller.java — 예약 생성
public CreateReservationResult createReservation(String memberId, Long seatId,
                                                 LocalDateTime startDt, LocalDateTime endDt, int visitorCount) {
    try (Connection con = dataSource.getConnection();                  // ① 풀에서 커넥션
         CallableStatement cs = con.prepareCall(COMMAND_SQL)) {        // ② 호출 문장 준비

        bindCommand(cs, CREATE, memberId, null, seatId, startDt, endDt, visitorCount, null);  // ③ IN/OUT 바인딩
        cs.execute();                                                  // ④ 실행 (프로시저가 COMMIT)

        long id = cs.getLong(COMMAND_OUT_ID);                          // ⑤ OUT 값 읽기
        Long reservationId = cs.wasNull() ? null : id;
        return new CreateReservationResult(reservationId, cs.getInt(COMMAND_RESULT_CODE));

    } catch (SQLException e) {                                         // 접속 오류 등 → 500
        throw new RuntimeException("SP_CATCHTABLE_COMMAND(CREATE) 호출 실패", e);
    }                                                                  // ⑥ try-with-resources 로 자동 close
}
```

**트랜잭션 처리**
- 프로시저가 직접 `COMMIT`/`ROLLBACK` 한다. 그래서 이 기능의 서비스 메서드에는 `@Transactional` 을 걸지 않았다.
- `dataSource.getConnection()` 으로 받은 독립 커넥션에서 호출한다. JPA 트랜잭션과 섞이지 않는다.

### (2) 조회 프로시저 — REF CURSOR를 `ResultSet` 으로

```java
static final String QUERY_SQL = "{call SP_CATCHTABLE_QUERY(?, ?, ?, ?, ?, ?, ?)}";   // OUT 7 = SYS_REFCURSOR

// OwnerProcedureCaller.findTopSeats — 조회 전용이라 JdbcTemplate.execute 로 호출 (진행 중인 트랜잭션 커넥션 사용)
return jdbcTemplate.execute(QUERY_SQL, (CallableStatementCallback<List<PopularSeat>>) cs -> {
    bindQuery(cs, POPULAR_SEATS, cafeId, null, from.atStartOfDay(), to.plusDays(1).atStartOfDay(), null);
    cs.execute();
    List<PopularSeat> list = new ArrayList<>();
    try (ResultSet rs = cs.getObject(7, ResultSet.class)) {          // REF CURSOR → ResultSet
        while (rs.next()) {
            list.add(new PopularSeat(rs.getLong("SEAT_ID"), rs.getString("SEAT_NUM"),
                    rs.getString("ZONE_NAME"), rs.getLong("RESV_COUNT")));
        }
    }
    return list;
});
```

### (3) 단순 SQL — `JdbcTemplate`

```java
// common/DbClock.java — 요구사항 "시각은 DB 서버 SYSDATE 기준"
public LocalDateTime now() {
    return jdbcTemplate.queryForObject("SELECT SYSDATE FROM DUAL", LocalDateTime.class);
}
```

웹 서버와 DB 서버의 시계가 달라도, 좌석의 현재 상태와 남은 이용 시간은 프로시저와 같은 기준(SYSDATE)으로 계산된다.

### (4) JDBC로 구현한 기능

| 기능 (API) | 요구사항 | 호출 |
|---|---|---|
| 점주 신청 (A-06) | FR-03 | `SP_CATCHTABLE_COMMAND('OWNER_REGISTER')` |
| 예약 생성 (R-01) | FR-12~14 | `SP_CATCHTABLE_COMMAND('CREATE')` |
| 예약 취소 (R-04) | FR-15 | `SP_CATCHTABLE_COMMAND('CANCEL')` |
| 체크인 (R-05) | FR-16 | `SP_CATCHTABLE_COMMAND('CHECK_IN')` |
| 퇴실 (R-06) | FR-17 | `SP_CATCHTABLE_COMMAND('CHECK_OUT')` |
| 노쇼·자동 퇴실 | FR-18 | `SP_CATCHTABLE_COMMAND('EXPIRE')` — 앱이 아니라 DBMS_SCHEDULER가 5분마다 실행 |
| 예약 가능 슬롯 (C-04) | FR-11 | `SP_CATCHTABLE_QUERY('SLOTS')` |
| 점주 일일 예약·예약자 상세 (O-10, O-11) | FR-20 | `SP_CATCHTABLE_QUERY('OWNER_DAILY' / 'OWNER_DETAIL')` |
| 구역 통계·인기 좌석 (O-12) | FR-21 | `SP_CATCHTABLE_QUERY('ZONE_STATS' / 'POPULAR_SEATS')` |

---

## 1.4 DB 오류를 웹 응답으로 바꾸기

DB에서 생긴 오류는 두 경로로 웹에 전달된다. 응답 형식은 `{ code, dbCode, message }` 로 통일했다.

| 경로 | 예 | 처리 |
|---|---|---|
| 프로시저 OUT `p_result_code` | 예약 시간 중복 → `-20004` | `ApiException.throwIfFailed(code)` → `ErrorCode.fromDbCode` → **409** `RESV_TIME_CONFLICT` |
| 트리거·제약조건의 예외 (`SQLException`) | 예약이 남은 좌석 삭제 → `ORA-20010` | `GlobalExceptionHandler` 가 예외 원인을 거슬러 올라가 `SQLException.getErrorCode()` 를 찾음 → **409** `SEAT_HAS_RESERVATION` |

```java
@ExceptionHandler(Exception.class)
public ResponseEntity<ErrorResponse> handleOther(Exception e) {
    SQLException sql = findSqlException(e);                 // JPA·JdbcTemplate 이 감싼 예외도 원인 사슬에서 찾는다
    if (sql != null) {
        ErrorCode fromDb = ErrorCode.fromDbCode(-sql.getErrorCode());   // ORA-20010 → -20010
        if (fromDb != null) return build(fromDb, null);
        if (sql.getErrorCode() == 2292) return build(ErrorCode.DATA_IN_USE, null);   // 자식 레코드 존재
        ...
    }
    return build(ErrorCode.INTERNAL_ERROR, null);
}
```

| DB 코드 | 의미 | HTTP |
|---|---|---|
| -20001 | 영업일·영업시간 밖, 30분 단위·최대 4시간 위반 | 422 |
| -20002 | 과거 또는 7일 초과 | 422 |
| -20003 | 적정인원 초과 | 422 |
| -20004 | 좌석 시간 중복 | 409 |
| -20005 | 회원의 같은 시간 다른 예약 | 409 |
| -20006 | 체크인 허용 시간 밖 | 422 |
| -20007 | 현재 상태에서 불가한 동작 | 422 |
| -20008 | 본인 예약 아님 | 403 |
| -20009 | 사용중지 좌석 | 422 |
| -20010 | 예약이 남은 좌석 삭제 | 409 |
| -20011 | 점주 등록 중복 | 409 |

---

## 1.5 검증 (테스트)

| 테스트 | 대상 | 방식 |
|---|---|---|
| `ProcedureCallerContractTest` (14개) | JDBC 호출 클래스 + 실제 프로시저·트리거 | 실제 Oracle에 호출해 결과 코드·커서 열·트리거 결과를 확인 |
| `AuthApiTest`, `CafeApiTest`, `ReservationApiTest`, `OwnerApiTest` 등 | REST API ↔ JPA ↔ DB | `MockMvc` 로 요청하고, 테스트가 끝나면 롤백 |
| 전체 | | **120개 모두 통과** (`./gradlew test`) |
