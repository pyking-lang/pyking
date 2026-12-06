// The Java implementation of the names declared in sys_external.pyk.
// Java requires the file name and the public class to match, so this
// one file is capitalised where its siblings are not.
//
// A Java program's arguments reach only its `main`, so the generated
// `main` of a program that imports sys leaves them, and its own class,
// in two system properties this class reads: `pyking.args` and
// `pyking.main`. A list is a java.util.List and a tuple the runtime's
// PykRuntime.T2, which the compiler writes beside every program.

public final class SysExternal {

    public static java.util.List<String> args() {
        Object held = System.getProperties().get("pyking.args");
        String[] given = held instanceof String[] ? (String[]) held : new String[0];
        return java.util.Collections.unmodifiableList(java.util.Arrays.asList(given));
    }

    public static java.util.List<PykRuntime.T2<String, String>> env() {
        java.util.ArrayList<PykRuntime.T2<String, String>> out =
            new java.util.ArrayList<PykRuntime.T2<String, String>>();
        for (java.util.Map.Entry<String, String> e : System.getenv().entrySet()) {
            out.add(new PykRuntime.T2<String, String>(e.getKey(), e.getValue()));
        }
        return java.util.Collections.unmodifiableList(out);
    }

    // The program's own class: what a Java program is run as.
    public static String prog_name() {
        Object held = System.getProperties().get("pyking.main");
        return held instanceof Class ? ((Class<?>) held).getSimpleName() : "";
    }

    // The directory that class was loaded from.
    public static String prog_path() {
        Object held = System.getProperties().get("pyking.main");
        if (!(held instanceof Class)) return "";
        try {
            java.io.File where = new java.io.File(
                ((Class<?>) held).getProtectionDomain().getCodeSource().getLocation().toURI());
            return where.getAbsolutePath();
        } catch (Exception unknown) {
            return "";
        }
    }

    public static String os() {
        String name = System.getProperty("os.name", "").toLowerCase(java.util.Locale.ROOT);
        if (name.startsWith("linux")) return "linux";
        if (name.startsWith("mac") || name.startsWith("darwin")) return "macos";
        if (name.startsWith("windows")) return "windows";
        if (name.startsWith("freebsd")) return "freebsd";
        return "unknown";
    }

    // A JVM cannot change the directory it works in, so the one a
    // program has chosen is kept in the system property `pyking.cwd`,
    // which FsExternal resolves every relative path against. A property
    // rather than a field: FsExternal then needs nothing of this class.
    public static String current_dir() {
        return System.getProperty("pyking.cwd", System.getProperty("user.dir", ""));
    }

    public static String host_set_current_dir(String path) {
        java.nio.file.Path wanted = java.nio.file.Paths.get(current_dir()).resolve(path);
        if (!java.nio.file.Files.exists(wanted)) return "No such file or directory";
        if (!java.nio.file.Files.isDirectory(wanted)) return "Not a directory";
        try {
            System.setProperty("pyking.cwd", wanted.toRealPath().toString());
        } catch (java.io.IOException problem) {
            return problem.getMessage() == null ? problem.toString() : problem.getMessage();
        }
        return "";
    }

    public static void host_exit(int code) {
        System.out.flush();
        System.exit(code);
    }
}
