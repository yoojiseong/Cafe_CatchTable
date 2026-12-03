package academic.cafecatchtable.domain;

import jakarta.persistence.*;
import lombok.AccessLevel;
import lombok.Getter;
import lombok.NoArgsConstructor;
import org.hibernate.annotations.Immutable;

import java.time.LocalDateTime;

@Entity
@Immutable
@Table(name = "RESERVATION")
@Getter
@NoArgsConstructor(access = AccessLevel.PROTECTED)
public class Reservation {

    @Id
    @Column(name = "RESERVATION_ID")
    private Long reservationId;

    @Column(name = "MEMBER_ID")
    private String memberId;

    @Column(name = "SEAT_ID")
    private Long seatId;

    @Column(name = "START_DT")
    private LocalDateTime startDt;

    @Column(name = "END_DT")
    private LocalDateTime endDt;

    @Column(name = "VISITOR_COUNT")
    private Integer visitorCount;

    @Column(name = "STATUS")
    private String status;

    @Column(name = "ACTUAL_IN")
    private LocalDateTime actualIn;

    @Column(name = "ACTUAL_OUT")
    private LocalDateTime actualOut;

    @Column(name = "CREATED_AT")
    private LocalDateTime createdAt;
}
