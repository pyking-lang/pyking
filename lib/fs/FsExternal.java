// The Java implementation of the names declared in fs_external.pyk.
// Java requires the file name and the public class to match, so this
// one file is capitalised where its siblings are not: the generated
// program calls FsExternal.host_read.
//
// Text is read as bytes and decoded strictly, so a file that is not
// UTF-8 fails here as it does on every other target. The last call's
// failure is kept as fs_external.pyk numbers it. readAllBytes and write
// rather than readString and writeString: the latter two arrived in
// Java 11, and this one file serves java8 as well.

import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.CodingErrorAction;
import java.nio.charset.StandardCharsets;
import java.nio.file.AccessDeniedException;
import java.nio.file.DirectoryNotEmptyException;
import java.nio.file.FileAlreadyExistsException;
import java.nio.file.Files;
import java.nio.file.NoSuchFileException;
import java.nio.file.NotDirectoryException;
import java.nio.file.Path;
import java.nio.file.Paths;

public final class FsExternal {

    private static int error = 0;
    private static String errorText = "";

    private static void failed(int kind, String text) {
        error = kind;
        errorText = text;
    }

    private static void fromHost(IOException problem) {
        String message = problem.getMessage() == null ? problem.toString() : problem.getMessage();
        if (problem instanceof NoSuchFileException) {
            failed(1, "No such file or directory");
        } else if (problem instanceof AccessDeniedException) {
            failed(2, "Permission denied");
        } else if (problem instanceof FileAlreadyExistsException) {
            failed(7, "File exists");
        } else if (problem instanceof NotDirectoryException) {
            failed(8, "Not a directory");
        } else if (problem instanceof DirectoryNotEmptyException) {
            failed(9, "Directory not empty");
        } else if (message.endsWith("Is a directory")) {
            failed(3, "Is a directory");
        } else {
            failed(6, message);
        }
    }

    public static String host_read(String filename) {
        failed(0, "");
        byte[] bytes;
        try {
            Path path = Paths.get(filename);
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
            return StandardCharsets.UTF_8.newDecoder()
                .onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT)
                .decode(ByteBuffer.wrap(bytes))
                .toString();
        } catch (CharacterCodingException problem) {
            failed(4, "not UTF-8");
            return "";
        }
    }

    public static void host_write(String filename, String text) {
        failed(0, "");
        try {
            Files.write(Paths.get(filename), text.getBytes(StandardCharsets.UTF_8));
        } catch (IOException problem) {
            fromHost(problem);
        }
    }

    public static int host_error() {
        return error;
    }

    public static String host_error_text() {
        return errorText;
    }

    public static boolean exists(String filename) {
        Path path = Paths.get(filename);
        return Files.isRegularFile(path);
    }
}
