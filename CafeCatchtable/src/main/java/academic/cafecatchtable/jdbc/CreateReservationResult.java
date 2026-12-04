package academic.cafecatchtable.jdbc;

/**
 * SP_RESERVE 의 OUT 파라미터를 담는 그릇 (호출은 ReservationProcedureCaller 가 한다).
 * @param reservationId OUT 6 p_reservation_id (실패 시 null)
 * @param resultCode    OUT 7 p_result_code (성공 0, 실패 -20001 ~ -20009)
 */
public record CreateReservationResult(Long reservationId, int resultCode) {}
