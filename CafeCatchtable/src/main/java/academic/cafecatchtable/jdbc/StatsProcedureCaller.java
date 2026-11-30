package academic.cafecatchtable.jdbc;

import org.springframework.stereotype.Repository;

import javax.sql.DataSource;
import java.sql.CallableStatement;
import java.sql.Connection;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.LocalDateTime;
import java.util.ArrayList;
import java.util.List;

import static academic.cafecatchtable.jdbc.CatchtableProcedure.*;

/**
 * 구역 통계 조회 (순수 JDBC) → SP_CATCHTABLE_QUERY('ZONE_STATS')
 * 사용처: O-12 GET /api/owner/cafes/{cafeId}/stats (FR-21, 질의 6·13)
 * 같은 화면의 인기 좌석 TOP 3(질의 14)는 OwnerProcedureCaller.findTopSeats → SP_CATCHTABLE_QUERY('POPULAR_SEATS').
 */
@Repository
public class StatsProcedureCaller {

    private final DataSource dataSource;

    public StatsProcedureCaller(DataSource dataSource) {
        this.dataSource = dataSource;
    }

    /**
     * 쓰는 인자: cafe_id, from(기간 시작, 포함), to(기간 끝, 미포함)
     * 서비스가 화면의 [from일, to일] 을 from 00:00 ~ (to+1일) 00:00 으로 바꿔서 넘긴다.
     * to <= from 이면 빈 커서가 온다.
     *
     * 커서 열 → ZoneStatRow (구역 1행, ZONE_NAME 순)
     *   ZONE_NAME, RESV_COUNT, AVG_STAY_MIN, OCCUPANCY_RATE(%), TURNOVER, NOSHOW_RATE(%)
     *   AVG_STAY_MIN·TURNOVER·NOSHOW_RATE 는 NULL 일 수 있어 getObject(col, Double.class) 로 받는다.
     *
     * 점주 본인 카페인지는 서비스가 호출 전에 검사한다.
     */
    public List<ZoneStatRow> getZoneStats(Long cafeId, LocalDateTime from, LocalDateTime toExclusive) {
        try (Connection con = dataSource.getConnection();
             CallableStatement cs = con.prepareCall(QUERY_SQL)) {

            bindQuery(cs, ZONE_STATS, cafeId, null, from, toExclusive, null);
            cs.execute();

            List<ZoneStatRow> list = new ArrayList<>();
            try (ResultSet rs = cursor(cs)) {
                while (rs.next()) {
                    list.add(new ZoneStatRow(
                            rs.getString("ZONE_NAME"),
                            rs.getLong("RESV_COUNT"),
                            rs.getObject("AVG_STAY_MIN", Double.class),
                            rs.getObject("OCCUPANCY_RATE", Double.class),
                            rs.getObject("TURNOVER", Double.class),
                            rs.getObject("NOSHOW_RATE", Double.class)));
                }
            }
            return list;

        } catch (SQLException e) {
            throw new RuntimeException("SP_CATCHTABLE_QUERY(ZONE_STATS) 호출 실패", e);
        }
    }
}
