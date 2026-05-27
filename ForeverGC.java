import java.util.ArrayList;
import java.util.List;

/**
 * 无限创建大对象，故意制造内存泄漏，让 JVM 疯狂 GC
 * 运行后：Young GC / Full GC 无限触发，GC 线程 CPU 100%
 */
public class ForeverGC {
    // 制造内存泄漏：list 一直持有对象，不释放
    private static final List<byte[]> LEAK_LIST = new ArrayList<>();

    public static void main(String[] args) {
        System.out.println("=== 开始无限 GC 测试程序 ===");
        System.out.println("作用：无限创建大对象 + 内存泄漏 → GC 线程 CPU 打满");

        // 无限循环
        while (true) {
            try {
                // 每次创建 1MB 大对象
                byte[] bigObj = new byte[1024 * 1024];
                
                // 关键：故意加到list里，造成内存泄漏，让GC无法回收
                LEAK_LIST.add(bigObj);

                // 让对象迅速进入老年代，触发 Full GC
                if (LEAK_LIST.size() % 100 == 0) {
                    System.gc(); // 主动触发GC
                }

            } catch (Throwable t) {
                // 内存溢出也继续跑，让GC一直疯狂工作
                t.printStackTrace();
            }
        }
    }
}
