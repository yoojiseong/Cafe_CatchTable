package academic.cafecatchtable.jdbc;

import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.core.PreparedStatementCallback;
import org.springframework.stereotype.Repository;

import java.sql.ResultSet;
import java.sql.Timestamp;
import java.time.LocalDate;
import java.util.ArrayList;
import java.util.List;

/**
 * C-04 예약 가능 시간대 (FR-11, 질의 4) — 순수 JDBC PreparedStatement
 * 사용처: GET /api/cafes/{cafeId}/slots
 *
 * 한 문장으로
 *   ① 카페 영업 시작·마감 시각을 그날 날짜에 붙이고 (영업요일이 아니면 0행)
 *   ② CONNECT BY LEVEL 로 30분 간격 슬롯을 만들어
 *   ③ 카페의 모든 좌석과 CROSS JOIN 한 뒤
 *   ④ 정원 미달·겹치는 예약(예약완료·이용중)이 있으면 AVAILABLE='N'
 * 을 계산한다. '사용중지' 좌석과 이미 지난 슬롯은 빠진다.
 */
@Repository
public class SlotQuery {

    /* 바인드: 1 날짜, 2 카페ID, 3 인원 */
    static final String SQL = """
            WITH P AS (
                SELECT CAST(? AS DATE) AS BASE_DATE, CAST(? AS NUMBER) AS CAFE_ID, CAST(? AS NUMBER) AS VISITORS
                  FROM DUAL
            ),
            CAFE_DAY AS (
                SELECT TRUNC(P.BASE_DATE)
                         + (TO_DATE(C.START_TIME, 'HH24:MI') - TRUNC(TO_DATE(C.START_TIME, 'HH24:MI'))) AS OPEN_DT,
                       TRUNC(P.BASE_DATE)
                         + (TO_DATE(C.END_TIME, 'HH24:MI') - TRUNC(TO_DATE(C.END_TIME, 'HH24:MI')))   AS CLOSE_DT
                  FROM CAFE C
                  JOIN P ON P.CAFE_ID = C.CAFE_ID
                 WHERE INSTR(',' || REPLACE(UPPER(C.OPERATING_DAYS), ' ', '') || ',',
                             ',' || UPPER(TO_CHAR(P.BASE_DATE, 'DY', 'NLS_DATE_LANGUAGE=ENGLISH')) || ',') > 0
            ),
            SLOT_DATA AS (
                SELECT D.OPEN_DT + (LEVEL - 1) / 48 AS SLOT_START
                  FROM CAFE_DAY D
                CONNECT BY LEVEL <= FLOOR((D.CLOSE_DT - D.OPEN_DT) * 48)
            )
            SELECT S.SEAT_ID,
                   S.SEAT_NUM,
                   Z.ZONE_NAME,
                   SD.SLOT_START,
                   CASE
                       WHEN S.CAPACITY < P.VISITORS THEN 'N'
                       WHEN EXISTS (
                           SELECT 1
                             FROM RESERVATION R
                            WHERE R.SEAT_ID = S.SEAT_ID
                              AND R.STATUS IN ('예약완료', '이용중')
                              AND SD.SLOT_START < R.END_DT
                              AND SD.SLOT_START + (1 / 48) > R.START_DT
                       ) THEN 'N'
                       ELSE 'Y'
                   END AS AVAILABLE
              FROM SEAT S
              JOIN ZONE Z ON Z.ZONE_ID = S.ZONE_ID
              JOIN P ON P.CAFE_ID = Z.CAFE_ID
             CROSS JOIN SLOT_DATA SD
             WHERE S.STATUS <> '사용중지'
               AND SD.SLOT_START > SYSDATE
             ORDER BY Z.ZONE_NAME, S.SEAT_NUM, SD.SLOT_START
            """;

    private final JdbcTemplate jdbcTemplate;

    public SlotQuery(JdbcTemplate jdbcTemplate) {
        this.jdbcTemplate = jdbcTemplate;
    }

    /**
     * 결과 → SlotRow (ZONE_NAME, SEAT_NUM, SLOT_START 순)
     *   - 슬롯은 30분 간격(09:00, 09:30, …), 각 슬롯 길이 30분.
     *   - 휴무일이면 0행 → 서비스가 호출 전에 422(-20001 "영업일이 아닙니다")로 먼저 거른다.
     *   - 적정인원 < 인원 인 좌석은 행은 오지만 AVAILABLE='N'.
     */
    public List<SlotRow> getAvailableSlots(Long cafeId, LocalDate date, int visitorCount) {
        return jdbcTemplate.execute(SQL, (PreparedStatementCallback<List<SlotRow>>) ps -> {
            ps.setTimestamp(1, Timestamp.valueOf(date.atStartOfDay()));
            ps.setLong(2, cafeId);
            ps.setInt(3, visitorCount);

            List<SlotRow> list = new ArrayList<>();
            try (ResultSet rs = ps.executeQuery()) {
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
        });
    }
}
