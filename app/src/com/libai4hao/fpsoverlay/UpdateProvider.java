package com.libai4hao.fpsoverlay;

import android.content.ContentProvider;
import android.content.ContentValues;
import android.database.Cursor;
import android.database.MatrixCursor;
import android.net.Uri;
import android.os.ParcelFileDescriptor;
import android.provider.OpenableColumns;

import java.io.File;
import java.io.FileNotFoundException;
import java.util.List;

/**
 * 只读地把缓存目录里的更新包 app.apk 借给系统安装器读。
 *
 * 没有 AndroidX 就没有 FileProvider，只能自己写；自己写 Provider 最怕路径越权，
 * 所以这里**不接收任何调用方给的路径**：uri 只认 content://<authority>/app.apk 一条，
 * 且 openFile 只允许 "r"，返回的文件必须是 cache/update/app.apk（canonical 路径比对）。
 *
 * manifest 上 exported=false、grantUriPermissions=true：第三方应用直接访问会被拒，
 * 只有拿到安装 Intent 的 FLAG_GRANT_READ_URI_PERMISSION 临时授权的系统安装器读得到。
 */
public final class UpdateProvider extends ContentProvider {

    static final String AUTHORITY = "com.libai4hao.fpsoverlay.update";
    private static final String SEGMENT = "app.apk";
    private static final String MIME = "application/vnd.android.package-archive";

    static Uri uriFor() {
        return Uri.parse("content://" + AUTHORITY + "/" + SEGMENT);
    }

    @Override
    public boolean onCreate() {
        return true;
    }

    @Override
    public String getType(Uri uri) {
        return resolve(uri) == null ? null : MIME;
    }

    @Override
    public Cursor query(Uri uri, String[] projection, String selection,
                        String[] selectionArgs, String sortOrder) {
        File f = resolve(uri);
        if (f == null) return null;
        String[] cols = projection != null && projection.length > 0
                ? projection
                : new String[]{OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE};
        MatrixCursor mc = new MatrixCursor(cols, 1);
        Object[] row = new Object[cols.length];
        for (int i = 0; i < cols.length; i++) {
            if (OpenableColumns.DISPLAY_NAME.equals(cols[i])) row[i] = SEGMENT;
            else if (OpenableColumns.SIZE.equals(cols[i])) row[i] = f.length();
            else row[i] = null;
        }
        mc.addRow(row);
        return mc;
    }

    @Override
    public ParcelFileDescriptor openFile(Uri uri, String mode) throws FileNotFoundException {
        if (!"r".equals(mode)) throw new SecurityException("update provider is read-only");
        File f = resolve(uri);
        if (f == null) throw new FileNotFoundException("no update apk");
        return ParcelFileDescriptor.open(f, ParcelFileDescriptor.MODE_READ_ONLY);
    }

    @Override
    public Uri insert(Uri uri, ContentValues values) {
        throw new UnsupportedOperationException("read-only");
    }

    @Override
    public int update(Uri uri, ContentValues values, String selection, String[] selectionArgs) {
        throw new UnsupportedOperationException("read-only");
    }

    @Override
    public int delete(Uri uri, String selection, String[] selectionArgs) {
        throw new UnsupportedOperationException("read-only");
    }

    /** 唯一合法目标：<cache>/update/app.apk；路径必须恰好一段 app.apk，其它路径、不存在、符号链接逃逸都返回 null */
    private File resolve(Uri uri) {
        if (uri == null || uri.getQuery() != null) return null;
        List<String> segs = uri.getPathSegments();
        if (segs == null || segs.size() != 1 || !SEGMENT.equals(segs.get(0))) return null;
        try {
            File base = new File(getContext().getCacheDir(), "update").getCanonicalFile();
            File f = new File(base, SEGMENT).getCanonicalFile();
            if (!base.equals(f.getParentFile())) return null;
            return f.isFile() ? f : null;
        } catch (Throwable t) {
            return null;
        }
    }
}