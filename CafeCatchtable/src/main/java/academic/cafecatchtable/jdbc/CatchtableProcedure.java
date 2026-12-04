package academic.cafecatchtable.jdbc;

import java.sql.CallableStatement;
import java.sql.SQLException;
import java.sql.Timestamp;
import java.sql.Types;
import java.time.LocalDateTime;

/**
 * 저장 프로시저 2개(SP_RESERVE, SP_RESERVATION_STATUS)의 호출 문장과 인자 바인딩 도우미.
 * 프로시저 정의: Document/02_cafe_catchtable_db_build.sql 3-1, 3-2
 * 인자 순서를 여기 한곳에서만 다뤄 실수를 막는다.
 */
final class CatchtableProcedure {

    private CatchtableProcedure() {}

    /* ---------------- SP_RESERVE (예약 생성, 프로시저가 COMMIT) ---------------- */

    /** 1 p_member_id, 2 p_seat_id, 3 p_start_dt, 4 p_end_dt, 5 p_visitor_count, OUT 6 p_reservation_id, OUT 7 p_result_code */
    static final String RESERVE_SQL = "{call SP_RESERVE(?, ?, ?, ?, ?, ?, ?)}";
    static final int RESERVE_OUT_ID = 6;
    static final int RESERVE_RESULT_CODE = 7;

    static void bindReserve(CallableStatement cs, String memberId, Long seatId,
                            LocalDateTime startDt, LocalDateTime endDt, int visitorCount) throws SQLException {
        cs.setString(1, memberId);
        cs.setLong(2, seatId);
        setTimestamp(cs, 3, startDt);
        setTimestamp(cs, 4, endDt);
        cs.setInt(5, visitorCount);
        cs.registerOutParameter(RESERVE_OUT_ID, Types.NUMERIC);
        cs.registerOutParameter(RESERVE_RESULT_CODE, Types.INTEGER);
    }

    /* ---------------- SP_RESERVATION_STATUS (상태 전이, 프로시저가 COMMIT) ---------------- */

    /** 1 p_action, 2 p_reservation_id, 3 p_member_id, OUT 4 p_processed, OUT 5 p_result_code */
    static final String STATUS_SQL = "{call SP_RESERVATION_STATUS(?, ?, ?, ?, ?)}";
    static final int STATUS_PROCESSED = 4;
    static final int STATUS_RESULT_CODE = 5;

    static final String CANCEL = "CANCEL";
    static final String CHECK_IN = "CHECK_IN";
    static final String CHECK_OUT = "CHECK_OUT";
    // EXPIRE 는 스케줄러(JOB_EXPIRE_NOSHOW)만 실행한다

    static void bindStatus(CallableStatement cs, String action, Long reservationId, String memberId) throws SQLException {
        cs.setString(1, action);
        cs.setLong(2, reservationId);
        cs.setString(3, memberId);
        cs.registerOutParameter(STATUS_PROCESSED, Types.INTEGER);
        cs.registerOutParameter(STATUS_RESULT_CODE, Types.INTEGER);
    }

    private static void setTimestamp(CallableStatement cs, int i, LocalDateTime v) throws SQLException {
        if (v == null) cs.setNull(i, Types.TIMESTAMP); else cs.setTimestamp(i, Timestamp.valueOf(v));
    }
}
