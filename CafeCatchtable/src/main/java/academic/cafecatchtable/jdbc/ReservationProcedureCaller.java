package academic.cafecatchtable.jdbc;

import org.springframework.stereotype.Repository;

import javax.sql.DataSource;
import java.sql.CallableStatement;
import java.sql.Connection;
import java.sql.SQLException;
import java.time.LocalDateTime;

import static academic.cafecatchtable.jdbc.CatchtableProcedure.*;

/**
 * 저장 프로시저 2개 호출 (순수 JDBC, CallableStatement).
 *  - R-01 예약 생성           → SP_RESERVE
 *  - R-04/05/06 취소·체크인·퇴실 → SP_RESERVATION_STATUS(p_action)
 * 프로시저 정의: Document/02_cafe_catchtable_db_build.sql 3-1, 3-2
 *
 * 공통 규칙
 *  - 회원 ID 는 세션에서 꺼내 p_member_id 로 넘긴다 (요청 본문에서 받지 않음).
 *  - 프로시저가 COMMIT/ROLLBACK 을 직접 하므로 호출하는 서비스 메서드는 @Transactional 을 걸지 않았다.
 *    dataSource.getConnection() 으로 받은 Connection 은 autoCommit 기본값 그대로 쓰고 try-with-resources 로 닫는다.
 *  - OUT p_result_code : 성공 0, 실패 -20001 ~ -20010. 그대로 return 하면
 *    ReservationService 가 ApiException.throwIfFailed() 로 HTTP 오류로 바꾼다.
 *  - 프로시저가 예외를 p_result_code 로 바꿔 주므로 (트리거의 RAISE_APPLICATION_ERROR 포함)
 *    정상적인 규칙 위반은 SQLException 으로 오지 않는다. SQLException 은 접속 오류 등이므로 500 처리.
 *  - 예약행이 없으면(NO_DATA_FOUND) -20007 이 오지만, 서비스가 미리 존재 여부를 확인해 404 로 응답한다.
 *
 * 함께 실행되는 트리거 TRG_RESERVATION (RESERVATION 복합 트리거)
 *  - BEFORE : 프로시저 밖 직접 DML 차단(PKG_RESV_DML.G_ALLOWED), END_DT > START_DT,
 *             적정인원·사용중지 재확인은 INSERT 때만 → 사용중지된 좌석의 기존 예약도 취소·체크인·퇴실 가능
 *  - AFTER  : 체크인 → SEAT '이용중'('사용중지'는 그대로), 퇴실 → SEAT '빈자리'(현재 '이용중'일 때만).
 *             취소·노쇼는 좌석 상태를 바꾸지 않음. RESERVATION_LOG 에 이력 기록.
 *  (그래서 Reservation 엔티티는 @Immutable)
 *
 * 노쇼·자동 퇴실(SP_RESERVATION_STATUS('EXPIRE'))은 DBMS_SCHEDULER 작업 JOB_EXPIRE_NOSHOW 가
 * 5분마다 실행하므로 앱에서 호출하지 않는다 (FR-18).
 */
@Repository
public class ReservationProcedureCaller {

    /** Spring 이 application.properties 의 Oracle 설정으로 만든 커넥션 풀 */
    private final DataSource dataSource;

    public ReservationProcedureCaller(DataSource dataSource) {
        this.dataSource = dataSource;
    }

    /**
     * R-01 예약 생성 (FR-12 ~ FR-14) → SP_RESERVE
     *
     * IN  member_id, seat_id, start_dt, end_dt(서비스가 startDt + stayMinutes 로 계산), visitor_count
     * OUT 6 p_reservation_id → reservationId (실패 시 NULL → wasNull() 확인)
     * OUT 7 p_result_code    → resultCode
     *
     * 프로시저 검사 순서: 좌석·회원 행 FOR UPDATE 잠금 → 사용중지(-20009) → 현재 이후~7일(-20002)
     *   → 적정인원(-20003) → 영업요일·영업시간(-20001)
     *   → 예약 시간 규칙(-20001): 입실 HH:00/HH:30·초 00, 체류 30분 단위, 최대 240분
     *   → 좌석 시간 중복(-20004) → 회원 동시간 예약(-20005) → INSERT(트리거 이력) → COMMIT
     */
    public CreateReservationResult createReservation(String memberId, Long seatId,
                                                     LocalDateTime startDt, LocalDateTime endDt,
                                                     int visitorCount) {
        try (Connection con = dataSource.getConnection();
             CallableStatement cs = con.prepareCall(RESERVE_SQL)) {

            bindReserve(cs, memberId, seatId, startDt, endDt, visitorCount);
            cs.execute();

            long id = cs.getLong(RESERVE_OUT_ID);
            Long reservationId = cs.wasNull() ? null : id;   // 실패하면 NULL
            return new CreateReservationResult(reservationId, cs.getInt(RESERVE_RESULT_CODE));

        } catch (SQLException e) {
            throw new RuntimeException("SP_RESERVE 호출 실패", e);
        }
    }

    /**
     * R-04 예약 취소 (FR-15) → SP_RESERVATION_STATUS('CANCEL')
     * 검사: 본인 아님 -20008, '예약완료'가 아니거나 입실 시각이 지남 -20007 → STATUS='예약취소'
     */
    public int cancelReservation(Long reservationId, String memberId) {
        return changeStatus(CANCEL, reservationId, memberId);
    }

    /**
     * R-05 체크인 (FR-16) → SP_RESERVATION_STATUS('CHECK_IN')
     * 검사: 본인 아님 -20008, '예약완료' 아님 -20007, 입실예정 10분 전~15분 후 밖 -20006
     *      → ACTUAL_IN = SYSDATE, STATUS='이용중' → (트리거) SEAT '이용중'
     */
    public int checkIn(Long reservationId, String memberId) {
        return changeStatus(CHECK_IN, reservationId, memberId);
    }

    /**
     * R-06 퇴실 (FR-17) → SP_RESERVATION_STATUS('CHECK_OUT')
     * 검사: 본인 아님 -20008, '이용중' 아님 -20007 → ACTUAL_OUT = SYSDATE, STATUS='이용완료' → (트리거) SEAT '빈자리'
     */
    public int checkOut(Long reservationId, String memberId) {
        return changeStatus(CHECK_OUT, reservationId, memberId);
    }

    /** SP_RESERVATION_STATUS 단건 동작 공통 호출. 반환: p_result_code */
    private int changeStatus(String action, Long reservationId, String memberId) {
        try (Connection con = dataSource.getConnection();
             CallableStatement cs = con.prepareCall(STATUS_SQL)) {

            bindStatus(cs, action, reservationId, memberId);
            cs.execute();
            return cs.getInt(STATUS_RESULT_CODE);

        } catch (SQLException e) {
            throw new RuntimeException("SP_RESERVATION_STATUS(" + action + ") 호출 실패", e);
        }
    }
}
