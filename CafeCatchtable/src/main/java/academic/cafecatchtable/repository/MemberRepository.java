package academic.cafecatchtable.repository;

import academic.cafecatchtable.domain.Member;
import org.springframework.data.jpa.repository.JpaRepository;
import org.springframework.data.jpa.repository.Modifying;
import org.springframework.data.jpa.repository.Query;
import org.springframework.data.repository.query.Param;

public interface MemberRepository extends JpaRepository<Member, String> {

    /** A-06 점주 신청: 회원 권한 변경 (UPDATE MEMBER SET ROLE = ? WHERE MEMBER_ID = ?). 반환: 바뀐 행 수 */
    @Modifying(flushAutomatically = true, clearAutomatically = true)
    @Query("update Member m set m.role = :role where m.memberId = :memberId")
    int updateRole(@Param("memberId") String memberId, @Param("role") String role);
}
