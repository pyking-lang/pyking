// The Java implementation of the names declared in fs_external.pyk.
// Java requires the file name and the public class to match, so this
// one file is capitalised where its siblings are not: the generated
// program calls FsExternal.host_read.
//
// Text is read as bytes and decoded strictly, so a file that is not
// UTF-8 fails here as it does on every other target. The last call's
// failure is kept as fs_external.pyk numbers it. Nothing here is newer
// than Java 8 (readAllBytes rather than readString, no `var`): this one
// file serves java8 as well.
//
// A JVM cannot change the directory it works in, so `sys` keeps the one
// a program has chosen in the system property `pyking.cwd`, and every
// relative path is resolved against it here (`at`).

import java.io.IOException;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.io.Reader;
import java.io.Writer;
import java.nio.ByteBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.CharsetDecoder;
import java.nio.charset.CodingErrorAction;
import java.nio.charset.StandardCharsets;
import java.nio.file.AccessDeniedException;
import java.nio.file.DirectoryNotEmptyException;
import java.nio.file.DirectoryStream;
import java.nio.file.FileAlreadyExistsException;
import java.nio.file.FileSystemException;
import java.nio.file.Files;
import java.nio.file.LinkOption;
import java.nio.file.NoSuchFileException;
import java.nio.file.NotDirectoryException;
import java.nio.file.OpenOption;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.nio.file.StandardCopyOption;
import java.nio.file.StandardOpenOption;
import java.nio.file.attribute.BasicFileAttributes;
import java.nio.file.attribute.DosFileAttributeView;
import java.nio.file.attribute.PosixFileAttributeView;
import java.nio.file.attribute.PosixFilePermission;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.TimeUnit;

public final class FsExternal {

    private static int error = 0;
    private static String errorText = "";

    private static void failed(int kind, String text) {
        error = kind;
        errorText = text;
    }

    private static void fromHost(IOException problem) {
        String message = problem.getMessage() == null ? problem.toString() : problem.getMessage();
        if (problem instanceof FileSystemException && ((FileSystemException) problem).getReason() != null) {
            message = ((FileSystemException) problem).getReason();
        }
        if (problem instanceof NoSuchFileException) {
            failed(1, "No such file or directory");
        } else if (problem instanceof AccessDeniedException) {
            failed(2, "Permission denied");
        } else if (problem instanceof FileAlreadyExistsException) {
            failed(7, "File exists");
        } else if (problem instanceof NotDirectoryException || message.endsWith("Not a directory")) {
            failed(8, "Not a directory");
        } else if (problem instanceof DirectoryNotEmptyException || message.endsWith("Directory not empty")) {
            failed(9, "Directory not empty");
        } else if (message.endsWith("Is a directory")) {
            failed(3, "Is a directory");
        } else if (problem instanceof CharacterCodingException) {
            failed(4, "not UTF-8");
        } else if (message.endsWith("Invalid cross-device link")) {
            failed(12, message);
        } else {
            failed(6, message);
        }
    }

    // `name` as the program means it: a relative one is relative to the
    // directory it has chosen with sys.set_current_dir.
    private static Path at(String name) {
        String cwd = System.getProperty("pyking.cwd");
        Path given = Paths.get(name);
        return cwd == null || given.isAbsolute() ? given : Paths.get(cwd).resolve(given);
    }

    private static CharsetDecoder strict() {
        return StandardCharsets.UTF_8.newDecoder()
            .onMalformedInput(CodingErrorAction.REPORT)
            .onUnmappableCharacter(CodingErrorAction.REPORT);
    }

    // --- whole files ---

    public static String host_read(String name) {
        failed(0, "");
        byte[] bytes;
        try {
            Path path = at(name);
            if (Files.isDirectory(path)) {
                failed(3, "Is a directory");
                return "";
            }
            bytes = Files.readAllBytes(path);
        } catch (IOException problem) {
            fromHost(problem);
            return "";
        }
        try {
            return strict().decode(ByteBuffer.wrap(bytes)).toString();
        } catch (CharacterCodingException problem) {
            failed(4, "not UTF-8");
            return "";
        }
    }

    private static void put(String name, String text, OpenOption... options) {
        failed(0, "");
        try {
            Files.write(at(name), text.getBytes(StandardCharsets.UTF_8), options);
        } catch (IOException problem) {
            fromHost(problem);
        }
    }

    public static void host_write(String name, String text) {
        put(name, text);
    }

    public static void host_append(String name, String text) {
        put(name, text, StandardOpenOption.CREATE, StandardOpenOption.APPEND, StandardOpenOption.WRITE);
    }

    public static void host_create_new(String name, String text) {
        put(name, text, StandardOpenOption.CREATE_NEW, StandardOpenOption.WRITE);
    }

    public static int host_error() {
        return error;
    }

    public static String host_error_text() {
        return errorText;
    }

    public static boolean exists(String name) {
        return Files.isRegularFile(at(name));
    }

    // --- what is at a path ---

    private static int statSize = 0;
    private static int statModified = 0;
    private static boolean statReadonly = false;

    public static int host_stat(String name, boolean follow) {
        failed(0, "");
        Path path = at(name);
        LinkOption[] how = follow ? new LinkOption[0] : new LinkOption[] {LinkOption.NOFOLLOW_LINKS};
        BasicFileAttributes found;
        try {
            found = Files.readAttributes(path, BasicFileAttributes.class, how);
        } catch (IOException problem) {
            fromHost(problem);
            return -1;
        }
        int kind = found.isSymbolicLink() ? 3 : found.isDirectory() ? 2 : found.isRegularFile() ? 1 : 4;
        statSize = kind == 2 ? 0 : (int) Math.min(found.size(), Integer.MAX_VALUE);
        statModified = (int) found.lastModifiedTime().to(TimeUnit.SECONDS);
        statReadonly = readonly(path, how);
        return kind;
    }

    private static boolean readonly(Path path, LinkOption[] how) {
        try {
            PosixFileAttributeView posix = Files.getFileAttributeView(path, PosixFileAttributeView.class, how);
            if (posix != null) {
                Set<PosixFilePermission> permissions = posix.readAttributes().permissions();
                return !permissions.contains(PosixFilePermission.OWNER_WRITE)
                    && !permissions.contains(PosixFilePermission.GROUP_WRITE)
                    && !permissions.contains(PosixFilePermission.OTHERS_WRITE);
            }
            DosFileAttributeView dos = Files.getFileAttributeView(path, DosFileAttributeView.class, how);
            if (dos != null) {
                return dos.readAttributes().isReadOnly();
            }
        } catch (IOException problem) {
            return false;
        }
        return false;
    }

    public static int host_size() {
        return statSize;
    }

    public static int host_modified() {
        return statModified;
    }

    public static boolean host_readonly() {
        return statReadonly;
    }

    // --- directories ---

    private static List<String> entries = new ArrayList<String>();

    public static int host_list(String name) {
        failed(0, "");
        entries = new ArrayList<String>();
        try (DirectoryStream<Path> inside = Files.newDirectoryStream(at(name))) {
            for (Path entry : inside) {
                entries.add(entry.getFileName().toString());
            }
        } catch (IOException problem) {
            fromHost(problem);
            entries = new ArrayList<String>();
            return -1;
        }
        return entries.size();
    }

    public static String host_entry(int i) {
        return entries.get(i);
    }

    private interface Action {
        void run() throws IOException;
    }

    private static void act(Action action) {
        failed(0, "");
        try {
            action.run();
        } catch (IOException problem) {
            fromHost(problem);
        }
    }

    public static void host_create_dir(final String name) {
        act(new Action() {
            public void run() throws IOException {
                Files.createDirectory(at(name));
            }
        });
    }

    public static void host_remove_file(final String name) {
        act(new Action() {
            public void run() throws IOException {
                Files.delete(at(name));
            }
        });
    }

    public static void host_remove_dir(final String name) {
        act(new Action() {
            public void run() throws IOException {
                Files.delete(at(name));
            }
        });
    }

    public static void host_rename(final String source, final String dest) {
        act(new Action() {
            public void run() throws IOException {
                Files.move(at(source), at(dest), StandardCopyOption.REPLACE_EXISTING);
            }
        });
    }

    public static int host_copy_file(String source, String dest) {
        failed(0, "");
        InputStream in;
        try {
            in = Files.newInputStream(at(source));
        } catch (IOException problem) {
            fromHost(problem);
            return 1;
        }
        try {
            Files.copy(in, at(dest), StandardCopyOption.REPLACE_EXISTING);
        } catch (IOException problem) {
            fromHost(problem);
            return 2;
        } finally {
            try {
                in.close();
            } catch (IOException ignored) {
                // The copy is made or has failed already.
            }
        }
        return 0;
    }

    public static String host_temp_dir() {
        String dir = System.getProperty("java.io.tmpdir", "");
        while (dir.length() > 1 && (dir.endsWith("/") || dir.endsWith("\\"))) {
            dir = dir.substring(0, dir.length() - 1);
        }
        return dir;
    }

    public static String host_make_temp(String prefix, boolean dir) {
        failed(0, "");
        try {
            Path made = dir ? Files.createTempDirectory(prefix) : Files.createTempFile(prefix, "");
            return made.toString();
        } catch (IOException problem) {
            fromHost(problem);
            return "";
        }
    }

    public static String host_canonical(String name) {
        failed(0, "");
        try {
            return at(name).toRealPath().toString();
        } catch (IOException problem) {
            fromHost(problem);
            return "";
        }
    }

    public static void host_set_readonly(final String name, final boolean flag) {
        act(new Action() {
            public void run() throws IOException {
                Path path = at(name);
                PosixFileAttributeView posix = Files.getFileAttributeView(path, PosixFileAttributeView.class);
                if (posix != null) {
                    Set<PosixFilePermission> permissions = posix.readAttributes().permissions();
                    if (flag) {
                        permissions.remove(PosixFilePermission.OWNER_WRITE);
                        permissions.remove(PosixFilePermission.GROUP_WRITE);
                        permissions.remove(PosixFilePermission.OTHERS_WRITE);
                    } else {
                        permissions.add(PosixFilePermission.OWNER_WRITE);
                    }
                    posix.setPermissions(permissions);
                    return;
                }
                DosFileAttributeView dos = Files.getFileAttributeView(path, DosFileAttributeView.class);
                if (dos == null) {
                    throw new FileSystemException(name, null, "Operation not supported");
                }
                dos.setReadOnly(flag);
            }
        });
    }

    public static String host_read_link(String name) {
        failed(0, "");
        try {
            return Files.readSymbolicLink(at(name)).toString();
        } catch (IOException problem) {
            fromHost(problem);
            return "";
        }
    }

    public static void host_symlink(final String target, final String link) {
        act(new Action() {
            public void run() throws IOException {
                Files.createSymbolicLink(at(link), Paths.get(target));
            }
        });
    }

    // --- open files ---
    //
    // A reader decodes strictly as it reads, a block of characters at a
    // time, and keeps what it has not yet given out in `pending`.

    private static final class Open {
        final Reader in;
        final Writer out;
        final StringBuilder pending = new StringBuilder();
        boolean ended = false;

        Open(Reader in, Writer out) {
            this.in = in;
            this.out = out;
        }
    }

    private static final Map<Integer, Open> open = new HashMap<Integer, Open>();
    private static int nextNumber = 1;

    public static int host_open(String name, int mode) {
        failed(0, "");
        Open made;
        try {
            Path path = at(name);
            if (mode == 0) {
                made = new Open(new InputStreamReader(Files.newInputStream(path), strict()), null);
            } else {
                OpenOption[] how = mode == 1
                    ? new OpenOption[] {StandardOpenOption.CREATE, StandardOpenOption.TRUNCATE_EXISTING, StandardOpenOption.WRITE}
                    : new OpenOption[] {StandardOpenOption.CREATE, StandardOpenOption.APPEND, StandardOpenOption.WRITE};
                made = new Open(null, Files.newBufferedWriter(path, StandardCharsets.UTF_8, how));
            }
        } catch (IOException problem) {
            fromHost(problem);
            return -1;
        }
        int number = nextNumber++;
        open.put(number, made);
        return number;
    }

    private static Open find(int number) {
        Open found = open.get(number);
        if (found == null) {
            failed(10, "the file is closed");
        }
        return found;
    }

    private static Open reader(int number) {
        failed(0, "");
        Open found = find(number);
        if (found != null && found.in == null) {
            failed(6, "the file is not open for reading");
            return null;
        }
        return found;
    }

    private static final char[] block = new char[65536];

    // Reads one more block into `pending`; false at the end, or where
    // reading fails, which `error` then says.
    private static boolean fill(Open found) {
        if (found.ended) {
            return false;
        }
        int got;
        try {
            got = found.in.read(block, 0, block.length);
        } catch (IOException problem) {
            fromHost(problem);
            found.ended = true;
            return false;
        }
        if (got < 0) {
            found.ended = true;
            return false;
        }
        found.pending.append(block, 0, got);
        return true;
    }

    public static String host_read_line(int number) {
        Open found = reader(number);
        if (found == null) {
            return "";
        }
        while (found.pending.indexOf("\n") < 0 && fill(found)) {
            // Read until a line ends, or the file does.
        }
        if (error != 0) {
            return "";
        }
        if (found.pending.length() == 0) {
            failed(11, "the end of the file");
            return "";
        }
        int at = found.pending.indexOf("\n");
        String line;
        if (at < 0) {
            line = found.pending.toString();
            found.pending.setLength(0);
        } else {
            line = found.pending.substring(0, at);
            found.pending.delete(0, at + 1);
        }
        return line.endsWith("\r") ? line.substring(0, line.length() - 1) : line;
    }

    public static String host_read_chars(int number, int count) {
        Open found = reader(number);
        if (found == null) {
            return "";
        }
        while ((count < 0 || found.pending.codePointCount(0, found.pending.length()) < count) && fill(found)) {
            // Read until there are enough characters, or the file ends.
        }
        if (error != 0) {
            return "";
        }
        int units = found.pending.length();
        if (count >= 0 && found.pending.codePointCount(0, units) > count) {
            units = found.pending.offsetByCodePoints(0, count);
        }
        String text = found.pending.substring(0, units);
        found.pending.delete(0, units);
        return text;
    }

    public static boolean host_at_end(int number) {
        failed(0, "");
        Open found = find(number);
        if (found == null || found.in == null) {
            return true;
        }
        return found.pending.length() == 0 && !fill(found);
    }

    public static void host_write_to(int number, String text) {
        failed(0, "");
        Open found = find(number);
        if (found == null) {
            return;
        }
        if (found.out == null) {
            failed(6, "the file is not open for writing");
            return;
        }
        try {
            found.out.write(text);
        } catch (IOException problem) {
            fromHost(problem);
        }
    }

    public static void host_flush(int number) {
        failed(0, "");
        Open found = find(number);
        if (found == null || found.out == null) {
            return;
        }
        try {
            found.out.flush();
        } catch (IOException problem) {
            fromHost(problem);
        }
    }

    public static void host_close(int number) {
        failed(0, "");
        Open found = find(number);
        if (found == null) {
            return;
        }
        open.remove(number);
        try {
            if (found.in != null) {
                found.in.close();
            } else {
                found.out.close();
            }
        } catch (IOException problem) {
            fromHost(problem);
        }
    }
}
