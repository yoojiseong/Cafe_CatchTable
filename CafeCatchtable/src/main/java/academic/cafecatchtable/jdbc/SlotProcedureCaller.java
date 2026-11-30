package academic.cafecatchtable.jdbc;

import org.springframework.stereotype.Repository;

import javax.sql.DataSource;
import java.sql.CallableStatement;
import java.sql.Connection;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Timestamp;
import java.time.LocalDate;
import java.util.ArrayList;
import java.util.List;

import static academic.cafecatchtable.jdbc.CatchtableProcedure.*;

/**
 * 예약 가능 시간대 조회 (순수 JDBC) → SP_CATCHTABLE_QUERY('SLOTS')
 * 사용처: C-04 GET /api/cafes/{cafeId}/slots (FR-11, 질의 4)
 */
@Repository
public class SlotProcedureCaller {

    private final DataSource dataSource;

    public SlotProcedureCaller(DataSource dataSource) {
        this.dataSource = dataSource;
    }

    /**
     * 쓰는 인자: cafe_id, from(= 날짜 00:00, 프로시저가 TRUNC 해서 씀), visitor_count
     *
     * 커서 열 → SlotRow (ZONE_NAME, SEAT_NUM, SLOT_START 순으로 정렬되어 옴)
     *   SEAT_ID, SEAT_NUM, ZONE_NAME, SLOT_START(DATE), AVAILABLE('Y'/'N')
     *
     * 프로시저 동작 참고
     *   - 슬롯은 30분 간격(09:00, 09:30, …), 각 슬롯 길이 30분.
     *   - 휴무일이면 빈 커서 → 서비스가 호출 전에 422(-20001 "영업일이 아닙니다")로 먼저 거른다.
     *   - '사용중지' 좌석과 이미 지난 슬롯(SLOT_START <= SYSDATE)은 결과에서 빠진다.
     *   - 적정인원 < 인원 인 좌석은 행은 오지만 AVAILABLE='N'.
     *   - 카페가 없으면 ORA-01403(NO_DATA_FOUND) → 서비스가 미리 404 로 거른다.
     */
    public List<SlotRow> getAvailableSlots(Long cafeId, LocalDate date, int visitorCount) {
        try (Connection con = dataSource.getConnection();
             CallableStatement cs = con.prepareCall(QUERY_SQL)) {

            bindQuery(cs, SLOTS, cafeId, null, date.atStartOfDay(), null, visitorCount);
            cs.execute();

            List<SlotRow> list = new ArrayList<>();
            try (ResultSet rs = cursor(cs)) {
                while (rs.next()) {
                    Timestamp start = rs.getTimestamp("SLOT_START");
                    list.add(new SlotRow(
                            rs.getLong("SEAT_ID"),
                            rs.getString("SEAT_NUM"),
                            rs.getString("ZONE_NAME"),
                            start == null ? null : start.toLocalDateTime(),
                            "Y".equals(rs.getString("AVAILABLE"))));
                }
            }
            return list;

        } catch (SQLException e) {
            throw new RuntimeException("SP_CATCHTABLE_QUERY(SLOTS) 호출 실패", e);
        }
    }
}
