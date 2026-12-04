package academic.cafecatchtable.jdbc;

import java.time.LocalDateTime;

/** SlotQuery 결과 한 행 (SEAT_ID, SEAT_NUM, ZONE_NAME, SLOT_START, AVAILABLE) */
public record SlotRow(Long seatId, String seatNum, String zoneName, LocalDateTime slotStart, boolean available) {}
