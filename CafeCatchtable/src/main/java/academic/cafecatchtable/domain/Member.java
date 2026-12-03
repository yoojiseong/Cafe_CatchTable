package academic.cafecatchtable.domain;

import academic.cafecatchtable.common.Status;
import jakarta.persistence.*;
import lombok.AccessLevel;
import lombok.Getter;
import lombok.NoArgsConstructor;
import org.springframework.data.domain.Persistable;


@Entity
@Table(name = "MEMBER")
@Getter
@NoArgsConstructor(access = AccessLevel.PROTECTED)
public class Member implements Persistable<String> {

    @Id
    @Column(name = "MEMBER_ID")
    private String memberId;

    @Column(name = "PASSWORD", nullable = false)
    private String password;

    @Column(name = "NAME", nullable = false)
    private String name;

    @Column(name = "PHONE", nullable = false)
    private String phone;

    @Column(name = "ROLE", nullable = false)
    private String role;

    @Transient
    private boolean isNew = false;

    public static Member newUser(String memberId, String encodedPassword, String name, String phone) {
        Member m = new Member();
        m.memberId = memberId;
        m.password = encodedPassword;
        m.name = name;
        m.phone = phone;
        m.role = Status.ROLE_USER;
        m.isNew = true;
        return m;
    }

    @Override
    public String getId() { return memberId; }

    @Override
    public boolean isNew() { return isNew; }

    @PostPersist
    @PostLoad
    void markNotNew() { this.isNew = false; }
}
