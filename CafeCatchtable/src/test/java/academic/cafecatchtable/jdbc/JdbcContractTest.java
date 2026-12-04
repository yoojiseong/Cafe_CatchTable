package academic.cafecatchtable.jdbc;

import academic.cafecatchtable.dto.OwnerDto.OwnerReservationResponse;
import academic.cafecatchtable.dto.OwnerDto.PopularSeat;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.condition.EnabledIf;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.support.GeneratedKeyHolder;
import org.springframework.jdbc.support.KeyHolder;

import java.sql.PreparedStatement;
import java.time.LocalDate;
import java.time.LocalDateTime;
import java.util.ArrayList;
import java.util.List;
import java.util.Objects;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

/**
 * 순수 JDBC 클래스 계약 테스트 — 실제 Oracle 에서
 *  - CallableStatement : SP_RESERVE / SP_RESERVATION_STATUS (+ 트리거 TRG_RESERVATION 연쇄)
 *  - PreparedStatement : SlotQuery / StatsQuery / OwnerReservationQuery
 * 를 실행한다.
 * (Document/02_cafe_catchtable_db_build.sql 이 적용된 DB 가 필요하다)
 *
 * 주의: 프로시저가 직접 COMMIT 하므로 이 테스트는 롤백 방식을 쓸 수 없다.
 *       테스트 전용 회원·카페(ID 접두어 zzc)를 COMMIT 으로 만들고, @AfterEach 에서 지운다.
 */
@SpringBootTest
@EnabledIf("academic.cafecatchtable.support.OracleAvailable#isUp")
class JdbcContractTest {

    private static final String USER = "zzcuser01";
    private static final String OTHER_USER = "zzcuser02";
    private static final String OWNER = "zzcowner01";
    private static final String HASH = "$2a$10$OjewBF9Fq5BCqjUsIVwYvO4qTp2ZN8PBDaiaen3EzVTBW/Xmau59K";

    @Autowired ReservationProcedureCaller reservationCaller;
    @Autowired SlotQuery slotQuery;
    @Autowired StatsQuery statsQuery;
    @Autowired OwnerReservationQuery ownerQuery;
    @Autowired JdbcTemplate jdbc;

    private long cafeId;
    private long seatId;      // 2인석
    private long seatOff;     // 사용중지
    private final List<Long> createdReservations = new ArrayList<>();

    @BeforeEach
    void setUp() {
        cleanUp();   // 이전 실행이 중간에 끊겼을 때 남은 데이터 정리
        for (String id : List.of(USER, OTHER_USER, OWNER)) {
            jdbc.update("INSERT INTO MEMBER (MEMBER_ID, PASSWORD, NAME, PHONE, ROLE) VALUES (?, ?, ?, '010-9000-0000', 'USER')",
                    id, HASH, "계약테스트");
        }
        jdbc.update("INSERT INTO OWNER (OWNER_ID, BUSINESS_NUM) VALUES (?, '909-09-09090')", OWNER);
        cafeId = insert("INSERT INTO CAFE (OWNER_ID, CAFE_NAME, ADDRESS, PHONE, START_TIME, END_TIME, OPERATING_DAYS)"
                + " VALUES (?, 'ZZC계약테스트카페', '서울', '02-000-0000', '09:00', '22:00', 'Mon,Tue,Wed,Thu,Fri,Sat,Sun')",
                "CAFE_ID", OWNER);
        long zoneId = insert("INSERT INTO ZONE (CAFE_ID, ZONE_NAME) VALUES (?, 'ZZC홀')", "ZONE_ID", cafeId);
        seatId = insert("INSERT INTO SEAT (ZONE_ID, SEAT_NUM, SEAT_TYPE, CAPACITY, STATUS) VALUES (?, 'C-1', '2인석', 2, '빈자리')",
                "SEAT_ID", zoneId);
        seatOff = insert("INSERT INTO SEAT (ZONE_ID, SEAT_NUM, SEAT_TYPE, CAPACITY, STATUS) VALUES (?, 'C-2', '2인석', 2, '사용중지')",
                "SEAT_ID", zoneId);
    }

    @AfterEach
    void cleanUp() {
        List<Long> ids = jdbc.queryForList(
                "SELECT RESERVATION_ID FROM RESERVATION WHERE MEMBER_ID IN (?, ?)", Long.class, USER, OTHER_USER);
        ids.addAll(createdReservations);
        jdbc.update("DELETE FROM RESERVATION WHERE MEMBER_ID IN (?, ?)", USER, OTHER_USER);
        for (Long id : ids) jdbc.update("DELETE FROM RESERVATION_LOG WHERE RESERVATION_ID = ?", id);
        jdbc.update("DELETE FROM SEAT WHERE ZONE_ID IN (SELECT ZONE_ID FROM ZONE WHERE CAFE_ID IN (SELECT CAFE_ID FROM CAFE WHERE OWNER_ID = ?))", OWNER);
        jdbc.update("DELETE FROM ZONE WHERE CAFE_ID IN (SELECT CAFE_ID FROM CAFE WHERE OWNER_ID = ?)", OWNER);
        jdbc.update("DELETE FROM CAFE WHERE OWNER_ID = ?", OWNER);
        jdbc.update("DELETE FROM OWNER WHERE OWNER_ID IN (?, ?, ?)", OWNER, USER, OTHER_USER);
        jdbc.update("DELETE FROM MEMBER WHERE MEMBER_ID IN (?, ?, ?)", USER, OTHER_USER, OWNER);
        createdReservations.clear();
    }

    /* ------------------------------ SP_RESERVE ------------------------------ */

    @Test
    @DisplayName("SP_RESERVE: 성공하면 0과 예약번호, 행은 '예약완료', TRG_RESERVATION 이 INSERT 이력")
    void create_success() {
        LocalDateTime start = tomorrowAt(10, 0);
        CreateReservationResult r = reservationCaller.createReservation(USER, seatId, start, start.plusHours(2), 2);

        assertThat(r.resultCode()).isZero();
        assertThat(r.reservationId()).isNotNull();
        assertThat(statusOf(r.reservationId())).isEqualTo("예약완료");
        assertThat(jdbc.queryForObject("SELECT COUNT(*) FROM RESERVATION_LOG WHERE RESERVATION_ID = ? AND ACTION = 'INSERT'",
                Integer.class, r.reservationId())).isEqualTo(1);
    }

    @Test
    @DisplayName("SP_RESERVE: 실패하면 예약번호 null 과 오류 코드")
    void create_failures() {
        LocalDateTime start = tomorrowAt(10, 0);
        assertThat(reservationCaller.createReservation(USER, seatId, start, start.plusHours(2), 2).resultCode()).isZero();

        CreateReservationResult conflict = reservationCaller.createReservation(OTHER_USER, seatId, start.plusHours(1), start.plusHours(2), 1);
        assertThat(conflict.resultCode()).isEqualTo(-20004);
        assertThat(conflict.reservationId()).isNull();

        assertThat(reservationCaller.createReservation(USER, seatId, start.plusHours(5), start.plusHours(6), 1).resultCode())
                .isZero();   // 같은 회원이라도 시간이 안 겹치면 가능
        assertThat(reservationCaller.createReservation(USER, seatOff, start.plusHours(5), start.plusHours(6), 1).resultCode())
                .isEqualTo(-20009);   // 사용중지 (사용중지 검사가 회원 중복보다 먼저)
        assertThat(reservationCaller.createReservation(OTHER_USER, seatId, start.plusHours(3), start.plusHours(4), 3).resultCode())
                .isEqualTo(-20003);   // 정원 초과
        assertThat(reservationCaller.createReservation(OTHER_USER, seatId, tomorrowAt(7, 0), tomorrowAt(8, 0), 1).resultCode())
                .isEqualTo(-20001);   // 영업시간 밖
        LocalDateTime far = tomorrowAt(10, 0).plusDays(10);
        assertThat(reservationCaller.createReservation(OTHER_USER, seatId, far, far.plusHours(1), 1).resultCode())
                .isEqualTo(-20002);   // 7일 밖
    }

    @Test
    @DisplayName("SP_RESERVE: 입실 정각·30분, 체류 30분 단위·최대 4시간이 아니면 -20001")
    void create_timeRules() {
        LocalDateTime start = tomorrowAt(14, 0);
        assertThat(reservationCaller.createReservation(USER, seatId, tomorrowAt(14, 10), tomorrowAt(15, 10), 1).resultCode())
                .isEqualTo(-20001);   // 14:10 입실
        assertThat(reservationCaller.createReservation(USER, seatId, start, start.plusMinutes(45), 1).resultCode())
                .isEqualTo(-20001);   // 체류 45분
        assertThat(reservationCaller.createReservation(USER, seatId, start, start.plusHours(5), 1).resultCode())
                .isEqualTo(-20001);   // 체류 5시간
        assertThat(reservationCaller.createReservation(USER, seatId, tomorrowAt(14, 30), tomorrowAt(16, 0), 1).resultCode())
                .isZero();            // 14:30 입실, 체류 90분
    }

    /* ------------------------------ SP_RESERVATION_STATUS CANCEL ------------------------------ */

    @Test
    @DisplayName("STATUS CANCEL: 본인 아니면 -20008, 본인이면 0 → '예약취소', 다시 취소하면 -20007")
    void cancel() {
        LocalDateTime start = tomorrowAt(14, 0);
        long id = reservationCaller.createReservation(USER, seatId, start, start.plusHours(1), 1).reservationId();

        assertThat(reservationCaller.cancelReservation(id, OTHER_USER)).isEqualTo(-20008);
        assertThat(reservationCaller.cancelReservation(id, USER)).isZero();
        assertThat(statusOf(id)).isEqualTo("예약취소");
        assertThat(reservationCaller.cancelReservation(id, USER)).isEqualTo(-20007);   // 이미 취소됨
    }

    @Test
    @DisplayName("STATUS CANCEL: 다른 사람이 이용 중인 좌석의 예약을 취소해도 좌석은 계속 '이용중' (v3 3-2)")
    void cancel_keepsSeatInUse() {
        long inUse = directReservation(5.0 / 60, 1);   // 5분 뒤 입실 → 체크인 가능
        assertThat(reservationCaller.checkIn(inUse, USER)).isZero();
        assertThat(seatStatus(seatId)).isEqualTo("이용중");

        LocalDateTime start = tomorrowAt(14, 0);
        long other = reservationCaller.createReservation(OTHER_USER, seatId, start, start.plusHours(1), 1).reservationId();
        assertThat(reservationCaller.cancelReservation(other, OTHER_USER)).isZero();

        assertThat(seatStatus(seatId)).isEqualTo("이용중");
    }

    @Test
    @DisplayName("STATUS CANCEL: 좌석을 '사용중지'로 바꾼 뒤에도 기존 예약은 취소되고 좌석은 '사용중지' 유지 (v3 3-1, 3-2)")
    void cancel_onDisabledSeat() {
        LocalDateTime start = tomorrowAt(14, 0);
        long id = reservationCaller.createReservation(USER, seatId, start, start.plusHours(1), 1).reservationId();
        jdbc.update("UPDATE SEAT SET STATUS = '사용중지' WHERE SEAT_ID = ?", seatId);

        assertThat(reservationCaller.cancelReservation(id, USER)).isZero();
        assertThat(statusOf(id)).isEqualTo("예약취소");
        assertThat(seatStatus(seatId)).isEqualTo("사용중지");
        assertThat(reservationCaller.createReservation(USER, seatId, start, start.plusHours(1), 1).resultCode())
                .isEqualTo(-20009);   // 새 예약은 막힘
    }

    /* ------------------------------ STATUS CHECK_IN / CHECK_OUT ------------------------------ */

    @Test
    @DisplayName("STATUS CHECK_IN / CHECK_OUT: 좌석이 이용중 → 빈자리로 바뀐다")
    void checkInAndOut() {
        long id = directReservation(5.0 / 60, 1);   // 5분 뒤 입실 → 체크인 가능 시간

        assertThat(reservationCaller.checkOut(id, USER)).isEqualTo(-20007);   // 아직 이용중 아님
        assertThat(reservationCaller.checkIn(id, OTHER_USER)).isEqualTo(-20008);
        assertThat(reservationCaller.checkIn(id, USER)).isZero();
        assertThat(statusOf(id)).isEqualTo("이용중");
        assertThat(seatStatus(seatId)).isEqualTo("이용중");   // TRG_RESERVATION

        assertThat(reservationCaller.checkOut(id, USER)).isZero();
        assertThat(statusOf(id)).isEqualTo("이용완료");
        assertThat(seatStatus(seatId)).isEqualTo("빈자리");
        assertThat(jdbc.queryForObject("SELECT COUNT(*) FROM RESERVATION WHERE RESERVATION_ID = ? AND ACTUAL_IN IS NOT NULL AND ACTUAL_OUT IS NOT NULL",
                Integer.class, id)).isEqualTo(1);
    }

    @Test
    @DisplayName("STATUS CHECK_IN: 입실 10분 전~15분 후 밖이면 -20006")
    void checkIn_outsideWindow() {
        long id = directReservation(3, 1);   // 3시간 뒤 입실
        assertThat(reservationCaller.checkIn(id, USER)).isEqualTo(-20006);
    }

    /* ------------------------------ SP_RESERVATION_STATUS EXPIRE (스케줄러 전용, 커서 루프) ------------------------------ */

    @Test
    @DisplayName("STATUS EXPIRE: 퇴실예정이 지난 '이용중' → '이용완료'(ACTUAL_OUT = END_DT, 좌석 빈자리), 입실+15분 지난 '예약완료' → '노쇼'")
    void expire() {
        long inUse = directReservation(-2, 1);            // 2시간 전 입실, 1시간 전 퇴실예정
        withDmlAllowed("UPDATE RESERVATION SET STATUS = '이용중', ACTUAL_IN = START_DT WHERE RESERVATION_ID = " + inUse);
        assertThat(seatStatus(seatId)).isEqualTo("이용중");
        long noShow = directReservation(-0.5, 1);         // 30분 전 입실예정, 체크인 안 함

        // 스케줄러(JOB_EXPIRE_NOSHOW)가 실행하는 것과 같은 호출
        jdbc.execute("DECLARE v_n NUMBER; v_rc NUMBER; BEGIN "
                + "SP_RESERVATION_STATUS(p_action => 'EXPIRE', p_processed => v_n, p_result_code => v_rc); END;");

        assertThat(statusOf(inUse)).isEqualTo("이용완료");
        assertThat(jdbc.queryForObject("SELECT COUNT(*) FROM RESERVATION WHERE RESERVATION_ID = ? AND ACTUAL_OUT = END_DT",
                Integer.class, inUse)).isEqualTo(1);
        assertThat(seatStatus(seatId)).isEqualTo("빈자리");
        assertThat(statusOf(noShow)).isEqualTo("노쇼");
        // 루프에서 바꾼 두 건 모두 트리거가 이력을 남김
        assertThat(jdbc.queryForObject("SELECT COUNT(*) FROM RESERVATION_LOG WHERE RESERVATION_ID IN (?, ?) AND ACTION = 'UPDATE'"
                + " AND NEW_STATUS IN ('이용완료', '노쇼')", Integer.class, inUse, noShow)).isEqualTo(2);
    }

    /* ------------------------------ TRG_SEAT (이용중 좌석 상태 보호) ------------------------------ */

    @Test
    @DisplayName("TRG_SEAT: 이용중 좌석을 직접 바꾸거나 직접 '이용중'으로 만들면 -20011, 체크인·퇴실(프로시저)은 통과")
    void seatTrigger_protectsInUse() {
        long id = directReservation(5.0 / 60, 1);
        assertThat(reservationCaller.checkIn(id, USER)).isZero();
        assertThat(seatStatus(seatId)).isEqualTo("이용중");                       // 프로시저 경유 → 허용

        assertThatThrownBy(() -> jdbc.update("UPDATE SEAT SET STATUS = '사용중지' WHERE SEAT_ID = ?", seatId))
                .hasMessageContaining("ORA-20011");
        assertThatThrownBy(() -> jdbc.update("UPDATE SEAT SET STATUS = '이용중' WHERE SEAT_ID = ?", seatOff))
                .hasMessageContaining("ORA-20011");
        jdbc.update("UPDATE SEAT SET SEAT_NUM = 'C-1', STATUS = '이용중' WHERE SEAT_ID = ?", seatId);   // 값이 그대로면 통과

        assertThat(reservationCaller.checkOut(id, USER)).isZero();
        assertThat(seatStatus(seatId)).isEqualTo("빈자리");                       // 프로시저 경유 → 허용
    }

    /* ------------------------------ SlotQuery ------------------------------ */

    @Test
    @DisplayName("SlotQuery: 30분 간격, 예약된 시간대는 available=false, 사용중지 좌석은 빠진다")
    void slots() {
        LocalDateTime start = tomorrowAt(10, 0);
        assertThat(reservationCaller.createReservation(USER, seatId, start, start.plusHours(1), 1).resultCode()).isZero();

        List<SlotRow> rows = slotQuery.getAvailableSlots(cafeId, start.toLocalDate(), 1);

        assertThat(rows).hasSize(26)                                       // 09:00 ~ 21:30, 30분 간격
                .allMatch(r -> r.seatId() == seatId);                      // seatOff 제외
        assertThat(rows.get(0).slotStart()).isEqualTo(tomorrowAt(9, 0));
        assertThat(rows.get(1).slotStart()).isEqualTo(tomorrowAt(9, 30));
        assertThat(availableAt(rows, tomorrowAt(9, 30))).isTrue();
        assertThat(availableAt(rows, tomorrowAt(10, 0))).isFalse();
        assertThat(availableAt(rows, tomorrowAt(10, 30))).isFalse();
        assertThat(availableAt(rows, tomorrowAt(11, 0))).isTrue();          // 끝 = 다음 시작은 허용
        assertThat(rows.get(0).seatNum()).isEqualTo("C-1");
        assertThat(rows.get(0).zoneName()).isEqualTo("ZZC홀");
    }

    @Test
    @DisplayName("SlotQuery: 정원보다 인원이 많으면 행은 오지만 모두 available=false")
    void slots_capacity() {
        List<SlotRow> rows = slotQuery.getAvailableSlots(cafeId, tomorrowAt(0, 0).toLocalDate(), 3);
        assertThat(rows).isNotEmpty().noneMatch(SlotRow::available);
    }

    /* ------------------------------ StatsQuery ------------------------------ */

    @Test
    @DisplayName("StatsQuery: 구역별 한 행, 백분율 값")
    void zoneStats() {
        long id = directReservation(-48, 2);
        withDmlAllowed("UPDATE RESERVATION SET STATUS = '노쇼' WHERE RESERVATION_ID = " + id);
        LocalDate today = today();

        List<ZoneStatRow> rows = statsQuery.getZoneStats(cafeId,
                today.minusDays(6).atStartOfDay(), today.plusDays(1).atStartOfDay());

        assertThat(rows).singleElement().satisfies(z -> {
            assertThat(z.zoneName()).isEqualTo("ZZC홀");
            assertThat(z.resvCount()).isEqualTo(1L);
            assertThat(z.noshowRate()).isEqualTo(100.0);
            assertThat(z.avgStayMin()).isNull();   // 이용완료 없음
        });
    }

    /* ------------------------------ OwnerReservationQuery ------------------------------ */

    @Test
    @DisplayName("OwnerReservationQuery: 일일 목록·상세·인기 좌석")
    void ownerQueries() {
        LocalDateTime start = tomorrowAt(10, 0);
        long id = reservationCaller.createReservation(USER, seatId, start, start.plusHours(2), 2).reservationId();
        long canceled = reservationCaller.createReservation(OTHER_USER, seatId, start.plusHours(3), start.plusHours(4), 1).reservationId();
        assertThat(reservationCaller.cancelReservation(canceled, OTHER_USER)).isZero();
        LocalDate day = start.toLocalDate();

        List<OwnerReservationResponse> daily = ownerQuery.findDailyReservations(cafeId, day);
        assertThat(daily).extracting(OwnerReservationResponse::reservationId).containsExactly(id, canceled);
        assertThat(daily.get(0).memberName()).isEqualTo("계약테스트");
        assertThat(daily.get(0).startDt()).isEqualTo(start);

        assertThat(ownerQuery.findReservationWithOwner(id)).hasValueSatisfying(o -> {
            assertThat(o.ownerId()).isEqualTo(OWNER);
            assertThat(o.reservation().seatNum()).isEqualTo("C-1");
        });
        assertThat(ownerQuery.findReservationWithOwner(-1L)).isEmpty();

        List<PopularSeat> top = ownerQuery.findTopSeats(cafeId, day, day);
        assertThat(top).singleElement().satisfies(p -> {
            assertThat(p.seatId()).isEqualTo(seatId);
            assertThat(p.resvCount()).isEqualTo(1L);   // '예약취소' 제외
        });
    }

    /* ------------------------------ 도우미 ------------------------------ */

    private static boolean availableAt(List<SlotRow> rows, LocalDateTime t) {
        return rows.stream().filter(r -> r.slotStart().equals(t)).findFirst().orElseThrow().available();
    }

    private LocalDate today() {
        return jdbc.queryForObject("SELECT TRUNC(SYSDATE) FROM DUAL", java.sql.Date.class).toLocalDate();
    }

    private LocalDateTime tomorrowAt(int h, int m) {
        return today().plusDays(1).atTime(h, m);
    }

    /** 시간 조건을 맞추기 위해 프로시저 없이 '예약완료' 행을 COMMIT 으로 넣는다 */
    private long directReservation(double startOffsetHours, double hours) {
        withDmlAllowed("INSERT INTO RESERVATION (MEMBER_ID, SEAT_ID, START_DT, END_DT, VISITOR_COUNT, STATUS)"
                + " VALUES ('" + USER + "', " + seatId + ", SYSDATE + " + startOffsetHours + "/24, SYSDATE + "
                + (startOffsetHours + hours) + "/24, 1, '예약완료')");
        Long id = jdbc.queryForObject("SELECT MAX(RESERVATION_ID) FROM RESERVATION WHERE MEMBER_ID = ?", Long.class, USER);
        createdReservations.add(id);
        return id;
    }

    /**
     * PKG_RESV_DML.G_ALLOWED 는 세션 변수라 TRUE 설정과 DML 이 같은 커넥션에서 실행되어야 한다.
     * 커넥션 풀이 다른 커넥션을 줄 수 있으므로 한 PL/SQL 블록으로 묶어 실행·COMMIT 한다.
     */
    private void withDmlAllowed(String dml) {
        jdbc.execute("BEGIN PKG_RESV_DML.G_ALLOWED := TRUE; " + dml + "; PKG_RESV_DML.G_ALLOWED := FALSE; COMMIT; "
                + "EXCEPTION WHEN OTHERS THEN PKG_RESV_DML.G_ALLOWED := FALSE; RAISE; END;");
    }

    private String statusOf(long id) {
        return jdbc.queryForObject("SELECT STATUS FROM RESERVATION WHERE RESERVATION_ID = ?", String.class, id);
    }

    private String seatStatus(long id) {
        return jdbc.queryForObject("SELECT STATUS FROM SEAT WHERE SEAT_ID = ?", String.class, id);
    }

    private long insert(String sql, String keyColumn, Object... args) {
        KeyHolder kh = new GeneratedKeyHolder();
        jdbc.update(con -> {
            PreparedStatement ps = con.prepareStatement(sql, new String[]{keyColumn});
            for (int i = 0; i < args.length; i++) ps.setObject(i + 1, args[i]);
            return ps;
        }, kh);
        return Objects.requireNonNull(kh.getKey()).longValue();
    }
}
