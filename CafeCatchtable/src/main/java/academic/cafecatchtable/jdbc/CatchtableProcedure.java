package academic.cafecatchtable.jdbc;

import java.sql.CallableStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Timestamp;
import java.sql.Types;
import java.time.LocalDateTime;

/**
 * SP_CATCHTABLE_COMMAND / SP_CATCHTABLE_QUERY 호출 문장과 인자 바인딩 도우미.
 * 프로시저 정의: Document/02_cafe_catchtable_db_build.sql 3-1, 3-2
 *
 * 두 프로시저는 여러 기능을 하나로 합친 것이라 인자가 많고, 기능마다 쓰는 인자가 다르다.
 * 쓰지 않는 인자는 NULL 로 넘긴다. 인자 순서를 여기 한곳에서만 다뤄 실수를 막는다.
 */
final class CatchtableProcedure {

    private CatchtableProcedure() {}

    /* ---------------- SP_CATCHTABLE_COMMAND (데이터 변경, 프로시저가 COMMIT) ---------------- */

    /**
     * 1 p_action, 2 p_member_id, 3 p_reservation_id, 4 p_seat_id, 5 p_start_dt, 6 p_end_dt,
     * 7 p_visitor_count, 8 p_business_num, OUT 9 p_out_id, OUT 10 p_result_code
     */
    static final String COMMAND_SQL = "{call SP_CATCHTABLE_COMMAND(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)}";
    static final int COMMAND_OUT_ID = 9;
    static final int COMMAND_RESULT_CODE = 10;

    static final String CREATE = "CREATE";
    static final String CANCEL = "CANCEL";
    static final String CHECK_IN = "CHECK_IN";
    static final String CHECK_OUT = "CHECK_OUT";
    static final String OWNER_REGISTER = "OWNER_REGISTER";
    // EXPIRE 는 스케줄러(JOB_EXPIRE_NOSHOW)만 실행한다

    /** IN 1~8 을 설정하고 OUT 9(p_out_id), 10(p_result_code)을 등록한다 */
    static void bindCommand(CallableStatement cs, String action, String memberId, Long reservationId,
                            Long seatId, LocalDateTime startDt, LocalDateTime endDt,
                            Integer visitorCount, String businessNum) throws SQLException {
        cs.setString(1, action);
        setString(cs, 2, memberId);
        setLong(cs, 3, reservationId);
        setLong(cs, 4, seatId);
        setTimestamp(cs, 5, startDt);
        setTimestamp(cs, 6, endDt);
        setInt(cs, 7, visitorCount);
        setString(cs, 8, businessNum);
        cs.registerOutParameter(COMMAND_OUT_ID, Types.NUMERIC);
        cs.registerOutParameter(COMMAND_RESULT_CODE, Types.INTEGER);
    }

    /* ---------------- SP_CATCHTABLE_QUERY (조회 전용, 커서 반환) ---------------- */

    /** 1 p_query, 2 p_cafe_id, 3 p_reservation_id, 4 p_from, 5 p_to, 6 p_visitor_count, OUT 7 p_cursor */
    static final String QUERY_SQL = "{call SP_CATCHTABLE_QUERY(?, ?, ?, ?, ?, ?, ?)}";
    static final int QUERY_CURSOR = 7;

    static final String SLOTS = "SLOTS";
    static final String ZONE_STATS = "ZONE_STATS";
    static final String OWNER_DAILY = "OWNER_DAILY";
    static final String OWNER_DETAIL = "OWNER_DETAIL";
    static final String POPULAR_SEATS = "POPULAR_SEATS";

    /** IN 1~6 을 설정하고 OUT 7(p_cursor)을 REF_CURSOR 로 등록한다 */
    static void bindQuery(CallableStatement cs, String query, Long cafeId, Long reservationId,
                          LocalDateTime from, LocalDateTime to, Integer visitorCount) throws SQLException {
        cs.setString(1, query);
        setLong(cs, 2, cafeId);
        setLong(cs, 3, reservationId);
        setTimestamp(cs, 4, from);
        setTimestamp(cs, 5, to);
        setInt(cs, 6, visitorCount);
        cs.registerOutParameter(QUERY_CURSOR, Types.REF_CURSOR);
    }

    /** 실행 후 OUT 7 커서 → ResultSet (호출한 쪽에서 try-with-resources 로 닫는다) */
    static ResultSet cursor(CallableStatement cs) throws SQLException {
        return cs.getObject(QUERY_CURSOR, ResultSet.class);
    }

    /* ---------------- null 이면 setNull ---------------- */

    private static void setString(CallableStatement cs, int i, String v) throws SQLException {
        if (v == null) cs.setNull(i, Types.VARCHAR); else cs.setString(i, v);
    }

    private static void setLong(CallableStatement cs, int i, Long v) throws SQLException {
        if (v == null) cs.setNull(i, Types.NUMERIC); else cs.setLong(i, v);
    }

    private static void setInt(CallableStatement cs, int i, Integer v) throws SQLException {
        if (v == null) cs.setNull(i, Types.NUMERIC); else cs.setInt(i, v);
    }

    private static void setTimestamp(CallableStatement cs, int i, LocalDateTime v) throws SQLException {
        if (v == null) cs.setNull(i, Types.TIMESTAMP); else cs.setTimestamp(i, Timestamp.valueOf(v));
    }
}
