package academic.cafecatchtable.jdbc;

import academic.cafecatchtable.dto.OwnerDto.OwnerReservationResponse;
import academic.cafecatchtable.dto.OwnerDto.PopularSeat;
import org.springframework.jdbc.core.CallableStatementCallback;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Repository;

import javax.sql.DataSource;
import java.sql.CallableStatement;
import java.sql.Connection;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Timestamp;
import java.time.LocalDate;
import java.time.LocalDateTime;
import java.util.ArrayList;
import java.util.List;
import java.util.Optional;

import static academic.cafecatchtable.jdbc.CatchtableProcedure.*;

/**
 * 점주 기능 저장프로시저 호출 — 프로시저 정의: Document/02_cafe_catchtable_db_build.sql 3-1, 3-2
 *  - O-10 일일 예약 타임라인 → SP_CATCHTABLE_QUERY('OWNER_DAILY')   : cafe_id, from(=날짜)
 *  - O-11 예약자 상세       → SP_CATCHTABLE_QUERY('OWNER_DETAIL')  : reservation_id
 *  - O-12 인기 좌석 TOP 3   → SP_CATCHTABLE_QUERY('POPULAR_SEATS') : cafe_id, from, to(미포함)
 *  - A-06 점주 신청         → SP_CATCHTABLE_COMMAND('OWNER_REGISTER') : member_id, business_num
 *
 * 조회는 SYS_REFCURSOR 를 Types.REF_CURSOR 로 받아 ResultSet 으로 읽는다.
 * 조회 전용(COMMIT 없음)이라 JdbcTemplate.execute 로 호출한다.
 * JdbcTemplate 은 진행 중인 트랜잭션의 커넥션을 그대로 쓰고, 커넥션·CallableStatement 를 알아서 닫는다.
 * 점주 등록은 프로시저가 COMMIT 하므로 ReservationProcedureCaller 처럼 dataSource.getConnection() 으로 호출한다.
 */
@Repository
public class OwnerProcedureCaller {

    /** OWNER_REGISTER 전용 결과 코드: 이미 점주이거나 사업자등록번호 중복 */
    public static final int DUPLICATE_OWNER = -20011;

    private final JdbcTemplate jdbcTemplate;
    private final DataSource dataSource;

    public OwnerProcedureCaller(JdbcTemplate jdbcTemplate, DataSource dataSource) {
        this.jdbcTemplate = jdbcTemplate;
        this.dataSource = dataSource;
    }

    /**
     * A-06 점주 신청 (FR-03) → SP_CATCHTABLE_COMMAND('OWNER_REGISTER')
     * OWNER INSERT 와 MEMBER.ROLE='OWNER' 변경을 한 번에 처리하고 COMMIT 한다.
     * 반환: p_result_code (0 정상, -20011 이미 점주·사업자번호 중복, 그 밖은 -20007)
     */
    public int registerOwner(String memberId, String businessNum) {
        try (Connection con = dataSource.getConnection();
             CallableStatement cs = con.prepareCall(COMMAND_SQL)) {

            bindCommand(cs, OWNER_REGISTER, memberId, null, null, null, null, null, businessNum);
            cs.execute();
            return cs.getInt(COMMAND_RESULT_CODE);

        } catch (SQLException e) {
            throw new RuntimeException("SP_CATCHTABLE_COMMAND(OWNER_REGISTER) 호출 실패", e);
        }
    }

    /** O-10: 선택한 날짜(00:00~24:00)에 걸친 카페의 모든 예약. 구역 → 좌석 → 시작 시각 순 */
    public List<OwnerReservationResponse> findDailyReservations(Long cafeId, LocalDate date) {
        return jdbcTemplate.execute(QUERY_SQL,
                (CallableStatementCallback<List<OwnerReservationResponse>>) cs -> {
                    bindQuery(cs, OWNER_DAILY, cafeId, null, date.atStartOfDay(), null, null);
                    cs.execute();

                    List<OwnerReservationResponse> list = new ArrayList<>();
                    try (ResultSet rs = cursor(cs)) {
                        while (rs.next()) list.add(toReservation(rs));
                    }
                    return list;
                });
    }

    /** O-11: 예약 1건 + 그 카페의 점주 ID (권한 검사용). 없으면 빈 Optional */
    public Optional<OwnedReservation> findReservationWithOwner(Long reservationId) {
        return jdbcTemplate.execute(QUERY_SQL,
                (CallableStatementCallback<Optional<OwnedReservation>>) cs -> {
                    bindQuery(cs, OWNER_DETAIL, null, reservationId, null, null, null);
                    cs.execute();

                    try (ResultSet rs = cursor(cs)) {
                        if (!rs.next()) return Optional.empty();
                        return Optional.of(new OwnedReservation(rs.getString("OWNER_ID"), toReservation(rs)));
                    }
                });
    }

    /** O-12: 기간 [from, to] 동안 예약이 많은 좌석 TOP 3 (예약취소 제외) */
    public List<PopularSeat> findTopSeats(Long cafeId, LocalDate from, LocalDate to) {
        return jdbcTemplate.execute(QUERY_SQL,
                (CallableStatementCallback<List<PopularSeat>>) cs -> {
                    // p_to 는 미포함 경계 → 종료일 다음날 00:00
                    bindQuery(cs, POPULAR_SEATS, cafeId, null, from.atStartOfDay(), to.plusDays(1).atStartOfDay(), null);
                    cs.execute();

                    List<PopularSeat> list = new ArrayList<>();
                    try (ResultSet rs = cursor(cs)) {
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

    /** OWNER_DAILY / OWNER_DETAIL 커서 한 행 */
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
