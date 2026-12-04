package academic.cafecatchtable.jdbc;

import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.core.PreparedStatementCallback;
import org.springframework.stereotype.Repository;

import java.sql.ResultSet;
import java.sql.Timestamp;
import java.time.LocalDateTime;
import java.util.ArrayList;
import java.util.List;

/**
 * O-12 구역별 통계 (FR-21, 질의 6·13) — 순수 JDBC PreparedStatement
 * 사용처: GET /api/owner/cafes/{cafeId}/stats
 * 같은 화면의 인기 좌석 TOP 3(질의 14)는 OwnerReservationQuery.findTopSeats.
 *
 * 구역마다 예약 수, 평균 체류(분), 점유율(%), 회전율, 노쇼율(%) 을 계산한다.
 *   점유율 = 예약된 좌석시간 / (좌석 수 × 기간 중 영업시간) × 100
 *   회전율 = 이용완료 건수 / 좌석 수
 *   노쇼율 = 노쇼 건수 / 예약 수 × 100
 */
@Repository
public class StatsQuery {

    /* 바인드: 1 카페ID, 2 기간 시작(포함), 3 기간 끝(미포함) */
    static final String SQL = """
            WITH P AS (
                SELECT CAST(? AS NUMBER) AS CAFE_ID, CAST(? AS DATE) AS FROM_DT, CAST(? AS DATE) AS TO_DT
                  FROM DUAL
            ),
            CAFE_INFO AS (
                SELECT C.START_TIME, C.END_TIME, C.OPERATING_DAYS
                  FROM CAFE C
                  JOIN P ON P.CAFE_ID = C.CAFE_ID
            ),
            CALENDAR_DAYS AS (
                SELECT TRUNC(P.FROM_DT) + LEVEL - 1 AS WORK_DATE
                  FROM P
                CONNECT BY LEVEL <= TRUNC(P.TO_DT) - TRUNC(P.FROM_DT) + 1
            ),
            OPEN_HOURS AS (
                SELECT NVL(SUM(
                           GREATEST(0,
                               (LEAST(D.WORK_DATE + (TO_DATE(CI.END_TIME, 'HH24:MI')
                                                     - TRUNC(TO_DATE(CI.END_TIME, 'HH24:MI'))), P.TO_DT)
                                - GREATEST(D.WORK_DATE + (TO_DATE(CI.START_TIME, 'HH24:MI')
                                                          - TRUNC(TO_DATE(CI.START_TIME, 'HH24:MI'))), P.FROM_DT)
                               ) * 24)
                       ), 0) AS TOTAL_OPEN_HOURS
                  FROM CALENDAR_DAYS D
                  CROSS JOIN CAFE_INFO CI
                  CROSS JOIN P
                 WHERE INSTR(',' || REPLACE(UPPER(CI.OPERATING_DAYS), ' ', '') || ',',
                             ',' || UPPER(TO_CHAR(D.WORK_DATE, 'DY', 'NLS_DATE_LANGUAGE=ENGLISH')) || ',') > 0
            ),
            ZONE_SEATS AS (
                SELECT Z.ZONE_ID, Z.ZONE_NAME, COUNT(S.SEAT_ID) AS SEAT_COUNT
                  FROM ZONE Z
                  JOIN P ON P.CAFE_ID = Z.CAFE_ID
                  LEFT JOIN SEAT S ON S.ZONE_ID = Z.ZONE_ID
                 GROUP BY Z.ZONE_ID, Z.ZONE_NAME
            ),
            RESV AS (
                SELECT S.ZONE_ID,
                       COUNT(*) AS RESV_COUNT,
                       AVG(CASE WHEN R.STATUS = '이용완료'
                                THEN (R.ACTUAL_OUT - R.ACTUAL_IN) * 1440 END) AS AVG_STAY_MIN,
                       SUM(CASE WHEN R.STATUS IN ('예약완료', '이용중', '이용완료')
                                THEN GREATEST(0, (LEAST(R.END_DT, P.TO_DT) - GREATEST(R.START_DT, P.FROM_DT)) * 24)
                                ELSE 0 END) AS RESERVED_HOURS,
                       SUM(CASE WHEN R.STATUS = '이용완료' THEN 1 ELSE 0 END) AS COMPLETED_COUNT,
                       SUM(CASE WHEN R.STATUS = '노쇼'     THEN 1 ELSE 0 END) AS NOSHOW_COUNT
                  FROM RESERVATION R
                  JOIN SEAT S ON S.SEAT_ID = R.SEAT_ID
                  JOIN ZONE Z ON Z.ZONE_ID = S.ZONE_ID
                  JOIN P ON P.CAFE_ID = Z.CAFE_ID
                 WHERE R.START_DT < P.TO_DT
                   AND R.END_DT   > P.FROM_DT
                 GROUP BY S.ZONE_ID
            )
            SELECT ZS.ZONE_NAME,
                   NVL(R.RESV_COUNT, 0) AS RESV_COUNT,
                   ROUND(R.AVG_STAY_MIN, 1) AS AVG_STAY_MIN,
                   ROUND(CASE WHEN ZS.SEAT_COUNT = 0 OR OH.TOTAL_OPEN_HOURS = 0 THEN 0
                              ELSE NVL(R.RESERVED_HOURS, 0) / (ZS.SEAT_COUNT * OH.TOTAL_OPEN_HOURS) * 100
                         END, 2) AS OCCUPANCY_RATE,
                   ROUND(NVL(R.COMPLETED_COUNT, 0) / NULLIF(ZS.SEAT_COUNT, 0), 2) AS TURNOVER,
                   ROUND(NVL(R.NOSHOW_COUNT, 0) / NULLIF(NVL(R.RESV_COUNT, 0), 0) * 100, 2) AS NOSHOW_RATE
              FROM ZONE_SEATS ZS
              CROSS JOIN OPEN_HOURS OH
              LEFT JOIN RESV R ON R.ZONE_ID = ZS.ZONE_ID
             ORDER BY ZS.ZONE_NAME
            """;

    private final JdbcTemplate jdbcTemplate;

    public StatsQuery(JdbcTemplate jdbcTemplate) {
        this.jdbcTemplate = jdbcTemplate;
    }

    /**
     * 서비스가 화면의 [from일, to일] 을 from 00:00 ~ (to+1일) 00:00 으로 바꿔서 넘긴다.
     * 결과 → ZoneStatRow (구역 1행, ZONE_NAME 순).
     * AVG_STAY_MIN·TURNOVER·NOSHOW_RATE 는 NULL 일 수 있어 getObject(col, Double.class) 로 받는다.
     * 점주 본인 카페인지는 서비스가 호출 전에 검사한다.
     */
    public List<ZoneStatRow> getZoneStats(Long cafeId, LocalDateTime from, LocalDateTime toExclusive) {
        // 기간이 비었으면 DB 에 가지 않는다
        if (from == null || toExclusive == null || !toExclusive.isAfter(from)) {
            return List.of();
        }
        return jdbcTemplate.execute(SQL, (PreparedStatementCallback<List<ZoneStatRow>>) ps -> {
            ps.setLong(1, cafeId);
            ps.setTimestamp(2, Timestamp.valueOf(from));
            ps.setTimestamp(3, Timestamp.valueOf(toExclusive));

            List<ZoneStatRow> list = new ArrayList<>();
            try (ResultSet rs = ps.executeQuery()) {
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
        });
    }
}
