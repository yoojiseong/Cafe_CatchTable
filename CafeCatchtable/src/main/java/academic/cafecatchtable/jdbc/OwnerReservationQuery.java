package academic.cafecatchtable.jdbc;

import academic.cafecatchtable.dto.OwnerDto.OwnerReservationResponse;
import academic.cafecatchtable.dto.OwnerDto.PopularSeat;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.core.PreparedStatementCallback;
import org.springframework.stereotype.Repository;

import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Timestamp;
import java.time.LocalDate;
import java.time.LocalDateTime;
import java.util.ArrayList;
import java.util.List;
import java.util.Optional;

/**
 * 점주 예약 조회 — 순수 JDBC PreparedStatement
 *  - O-10 일일 예약 타임라인 : DAILY_SQL
 *  - O-11 예약자 상세       : DETAIL_SQL (그 카페의 OWNER_ID 를 함께 읽어 서비스가 본인 카페인지 검사)
 *  - O-12 인기 좌석 TOP 3   : TOP_SEATS_SQL
 *
 * JdbcTemplate.execute(sql, PreparedStatementCallback) 으로 실행한다.
 * 진행 중인 트랜잭션의 커넥션을 그대로 쓰고, 커넥션·PreparedStatement 는 JdbcTemplate 이 닫는다.
 */
@Repository
public class OwnerReservationQuery {

    private static final String RESERVATION_COLUMNS = """
            r.RESERVATION_ID, r.SEAT_ID, s.SEAT_NUM, z.ZONE_NAME,
                   r.MEMBER_ID, m.NAME AS MEMBER_NAME, m.PHONE,
                   r.START_DT, r.END_DT, r.VISITOR_COUNT, r.STATUS,
                   r.ACTUAL_IN, r.ACTUAL_OUT, r.CREATED_AT""";

    /* 바인드: 1 카페ID, 2 다음날 00:00, 3 그날 00:00 — 그날 24:00 전에 시작하고 00:00 후에 끝나는 예약 */
    static final String DAILY_SQL = """
            SELECT %s
              FROM RESERVATION r
              JOIN SEAT   s ON s.SEAT_ID   = r.SEAT_ID
              JOIN ZONE   z ON z.ZONE_ID   = s.ZONE_ID
              JOIN MEMBER m ON m.MEMBER_ID = r.MEMBER_ID
             WHERE z.CAFE_ID  = ?
               AND r.START_DT < CAST(? AS DATE)
               AND r.END_DT   > CAST(? AS DATE)
             ORDER BY z.ZONE_NAME, s.SEAT_NUM, r.START_DT
            """.formatted(RESERVATION_COLUMNS);

    /* 바인드: 1 예약ID */
    static final String DETAIL_SQL = """
            SELECT %s,
                   c.OWNER_ID
              FROM RESERVATION r
              JOIN SEAT   s ON s.SEAT_ID   = r.SEAT_ID
              JOIN ZONE   z ON z.ZONE_ID   = s.ZONE_ID
              JOIN CAFE   c ON c.CAFE_ID   = z.CAFE_ID
              JOIN MEMBER m ON m.MEMBER_ID = r.MEMBER_ID
             WHERE r.RESERVATION_ID = ?
            """.formatted(RESERVATION_COLUMNS);

    /* 바인드: 1 카페ID, 2 기간 시작(포함), 3 기간 끝(미포함) — '예약취소' 제외 */
    static final String TOP_SEATS_SQL = """
            SELECT s.SEAT_ID, s.SEAT_NUM, z.ZONE_NAME, COUNT(*) AS RESV_COUNT
              FROM RESERVATION r
              JOIN SEAT s ON s.SEAT_ID = r.SEAT_ID
              JOIN ZONE z ON z.ZONE_ID = s.ZONE_ID
             WHERE z.CAFE_ID   = ?
               AND r.START_DT >= CAST(? AS DATE)
               AND r.START_DT <  CAST(? AS DATE)
               AND r.STATUS   <> '예약취소'
             GROUP BY s.SEAT_ID, s.SEAT_NUM, z.ZONE_NAME
             ORDER BY RESV_COUNT DESC, s.SEAT_NUM
             FETCH FIRST 3 ROWS ONLY
            """;

    private final JdbcTemplate jdbcTemplate;

    public OwnerReservationQuery(JdbcTemplate jdbcTemplate) {
        this.jdbcTemplate = jdbcTemplate;
    }

    /** O-10: 선택한 날짜(00:00~24:00)에 걸친 카페의 모든 예약. 구역 → 좌석 → 시작 시각 순 */
    public List<OwnerReservationResponse> findDailyReservations(Long cafeId, LocalDate date) {
        return jdbcTemplate.execute(DAILY_SQL, (PreparedStatementCallback<List<OwnerReservationResponse>>) ps -> {
            ps.setLong(1, cafeId);
            ps.setTimestamp(2, Timestamp.valueOf(date.plusDays(1).atStartOfDay()));
            ps.setTimestamp(3, Timestamp.valueOf(date.atStartOfDay()));

            List<OwnerReservationResponse> list = new ArrayList<>();
            try (ResultSet rs = ps.executeQuery()) {
                while (rs.next()) list.add(toReservation(rs));
            }
            return list;
        });
    }

    /** O-11: 예약 1건 + 그 카페의 점주 ID (권한 검사용). 없으면 빈 Optional */
    public Optional<OwnedReservation> findReservationWithOwner(Long reservationId) {
        return jdbcTemplate.execute(DETAIL_SQL, (PreparedStatementCallback<Optional<OwnedReservation>>) ps -> {
            ps.setLong(1, reservationId);

            try (ResultSet rs = ps.executeQuery()) {
                if (!rs.next()) return Optional.empty();
                return Optional.of(new OwnedReservation(rs.getString("OWNER_ID"), toReservation(rs)));
            }
        });
    }

    /** O-12: 기간 [from, to] 동안 예약이 많은 좌석 TOP 3 (예약취소 제외) */
    public List<PopularSeat> findTopSeats(Long cafeId, LocalDate from, LocalDate to) {
        return jdbcTemplate.execute(TOP_SEATS_SQL, (PreparedStatementCallback<List<PopularSeat>>) ps -> {
            ps.setLong(1, cafeId);
            ps.setTimestamp(2, Timestamp.valueOf(from.atStartOfDay()));
            ps.setTimestamp(3, Timestamp.valueOf(to.plusDays(1).atStartOfDay()));   // 종료일 다음날 00:00 (미포함)

            List<PopularSeat> list = new ArrayList<>();
            try (ResultSet rs = ps.executeQuery()) {
                while (rs.next()) {
                    list.add(new PopularSeat(rs.getLong("SEAT_ID"), rs.getString("SEAT_NUM"),
                            rs.getString("ZONE_NAME"), rs.getLong("RESV_COUNT")));
                }
            }
            return list;
        });
    }

    public record OwnedReservation(String ownerId, OwnerReservationResponse reservation) {}

    /* ------------------------------ 도우미 ------------------------------ */

    /** DAILY / DETAIL 결과 한 행 */
    private static OwnerReservationResponse toReservation(ResultSet rs) throws SQLException {
        return new OwnerReservationResponse(
                rs.getLong("RESERVATION_ID"),
                rs.getLong("SEAT_ID"),
                rs.getString("SEAT_NUM"),
                rs.getString("ZONE_NAME"),
                rs.getString("MEMBER_ID"),
                rs.getString("MEMBER_NAME"),
                rs.getString("PHONE"),
                toLdt(rs, "START_DT"),
                toLdt(rs, "END_DT"),
                rs.getInt("VISITOR_COUNT"),
                rs.getString("STATUS"),
                toLdt(rs, "ACTUAL_IN"),
                toLdt(rs, "ACTUAL_OUT"),
                toLdt(rs, "CREATED_AT"));
    }

    private static LocalDateTime toLdt(ResultSet rs, String col) throws SQLException {
        Timestamp ts = rs.getTimestamp(col);
        return ts == null ? null : ts.toLocalDateTime();
    }
}
