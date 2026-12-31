package app.glassmtp.link;

import android.Manifest;
import android.accounts.Account;
import android.content.ContentProviderOperation;
import android.content.ContentResolver;
import android.content.ContentUris;
import android.content.Context;
import android.content.OperationApplicationException;
import android.content.pm.PackageManager;
import android.database.Cursor;
import android.net.Uri;
import android.os.Build;
import android.os.RemoteException;
import android.provider.ContactsContract;
import android.provider.ContactsContract.CommonDataKinds.Email;
import android.provider.ContactsContract.CommonDataKinds.Phone;
import android.provider.ContactsContract.CommonDataKinds.StructuredName;
import android.provider.ContactsContract.Data;
import android.provider.ContactsContract.RawContacts;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

/** Everyone in the phone's contacts who has a phone number or email address, and changes to them. */
final class Contacts {
    static final String[] PERMISSIONS = {Manifest.permission.READ_CONTACTS};
    static final String[] EDITING = {Manifest.permission.READ_CONTACTS, Manifest.permission.WRITE_CONTACTS};
    private static final String CHANGED = "This contact has changed on your phone. Look at it again, then try once more.";

    static boolean isAllowed(Context context) {
        return context.checkSelfPermission(Manifest.permission.READ_CONTACTS) == PackageManager.PERMISSION_GRANTED;
    }

    static boolean canEdit(Context context) {
        return isAllowed(context) && context.checkSelfPermission(Manifest.permission.WRITE_CONTACTS) == PackageManager.PERMISSION_GRANTED;
    }

    /** What makes two entries of one contact the same. */
    private static String key(boolean isPhone, String value) {
        if (!isPhone) return "e" + value.trim().toLowerCase(java.util.Locale.ROOT);
        String digits = value.replaceAll("[^0-9+*#]", "");
        return "p" + (digits.isEmpty() ? value.trim() : digits);
    }

    static JSONObject all(Context context) throws JSONException {
        Map<Long, JSONObject> found = new LinkedHashMap<>();
        // The same number is often saved by several accounts.
        Set<String> seen = new HashSet<>();
        if (isAllowed(context)) try (Cursor row = context.getContentResolver().query(Data.CONTENT_URI,
            new String[] {Data.CONTACT_ID, Data.DISPLAY_NAME_PRIMARY, Data.MIMETYPE, Data.DATA1, Data.DATA2, Data.DATA3},
            Data.MIMETYPE + " IN (?, ?)", new String[] {Phone.CONTENT_ITEM_TYPE, Email.CONTENT_ITEM_TYPE}, null)) {
            while (row != null && row.moveToNext()) {
                String value = row.isNull(3) ? "" : row.getString(3).trim();
                if (value.isEmpty()) continue;
                long id = row.getLong(0);
                boolean isPhone = row.getString(2).equals(Phone.CONTENT_ITEM_TYPE);
                if (!seen.add(id + key(isPhone, value))) continue;
                JSONObject contact = found.get(id);
                if (contact == null) {
                    contact = new JSONObject().put("id", id).put("name", row.isNull(1) ? value : row.getString(1))
                        .put("phones", new JSONArray()).put("emails", new JSONArray());
                    found.put(id, contact);
                }
                CharSequence label = isPhone ? Phone.getTypeLabel(context.getResources(), row.getInt(4), row.getString(5))
                    : Email.getTypeLabel(context.getResources(), row.getInt(4), row.getString(5));
                contact.getJSONArray(isPhone ? "phones" : "emails").put(new JSONObject().put("label", label.toString()).put("value", value));
            }
        }
        return Events.make("contacts", "list", new JSONArray(found.values()));
    }

    /**
     * Adds a contact (id 0) or changes one. "phones" and "emails" hold only the changes: "old" is empty for a new one,
     * "new" for one to remove. Returns what went wrong, or null.
     */
    static String save(Context context, JSONObject request) throws JSONException {
        if (!canEdit(context)) return "Editing contacts is off in GlassMTP Link on your phone.";
        ContentResolver resolver = context.getContentResolver();
        long id = request.getLong("id");
        String name = request.getString("name").trim();
        ArrayList<ContentProviderOperation> changes = new ArrayList<>();
        long raw = 0;
        if (id == 0) {
            Account account = accountForNew(resolver);
            changes.add(ContentProviderOperation.newInsert(RawContacts.CONTENT_URI)
                .withValue(RawContacts.ACCOUNT_TYPE, account == null ? null : account.type)
                .withValue(RawContacts.ACCOUNT_NAME, account == null ? null : account.name).build());
            changes.add(insert(0, StructuredName.CONTENT_ITEM_TYPE).withValue(StructuredName.DISPLAY_NAME, name).build());
        } else {
            raw = unchanged(resolver, id, request.getString("was"));
            if (raw == 0) return CHANGED;
            if (!name.equals(request.getString("was"))) {
                long row = 0;
                try (Cursor names = resolver.query(Data.CONTENT_URI, new String[] {Data._ID}, Data.RAW_CONTACT_ID + " = ? AND " + Data.MIMETYPE + " = ?",
                    new String[] {String.valueOf(raw), StructuredName.CONTENT_ITEM_TYPE}, null)) {
                    if (names != null && names.moveToFirst()) row = names.getLong(0);
                }
                // Android works out the first and last name.
                changes.add((row == 0 ? insert(raw, StructuredName.CONTENT_ITEM_TYPE)
                    : ContentProviderOperation.newUpdate(ContentUris.withAppendedId(Data.CONTENT_URI, row)))
                    .withValue(StructuredName.DISPLAY_NAME, name).build());
            }
        }
        for (boolean isPhone : new boolean[] {true, false}) {
            String type = isPhone ? Phone.CONTENT_ITEM_TYPE : Email.CONTENT_ITEM_TYPE;
            JSONArray list = request.getJSONArray(isPhone ? "phones" : "emails");
            for (int i = 0; i < list.length(); i++) {
                String old = list.getJSONObject(i).getString("old"), value = list.getJSONObject(i).getString("new").trim();
                if (old.isEmpty()) {
                    if (!value.isEmpty()) changes.add(insert(raw, type).withValue(Data.DATA1, value)
                        .withValue(Data.DATA2, isPhone ? Phone.TYPE_MOBILE : Email.TYPE_HOME).build());
                    continue;
                }
                List<Uri> rows = rows(resolver, id, isPhone, old);
                if (rows.isEmpty()) return CHANGED;
                for (Uri row : rows) changes.add(value.isEmpty() ? ContentProviderOperation.newDelete(row).build()
                    : ContentProviderOperation.newUpdate(row).withValue(Data.DATA1, value).build());
            }
        }
        // All or nothing.
        try { if (!changes.isEmpty()) resolver.applyBatch(ContactsContract.AUTHORITY, changes); }
        catch (OperationApplicationException | RemoteException e) { return "Your phone couldn't save this contact."; }
        return null;
    }

    static String delete(Context context, JSONObject request) throws JSONException {
        if (!canEdit(context)) return "Editing contacts is off in GlassMTP Link on your phone.";
        long id = request.getLong("id");
        if (unchanged(context.getContentResolver(), id, request.getString("was")) == 0) return CHANGED;
        Uri contact = ContentUris.withAppendedId(ContactsContract.Contacts.CONTENT_URI, id);
        return context.getContentResolver().delete(contact, null, null) > 0 ? null : "Your phone couldn't delete this contact.";
    }

    /** The part of the contact that holds its name. 0 if the id now belongs to someone else, which happens when Android joins contacts. */
    private static long unchanged(ContentResolver resolver, long id, String name) {
        try (Cursor row = resolver.query(ContentUris.withAppendedId(ContactsContract.Contacts.CONTENT_URI, id),
            new String[] {ContactsContract.Contacts.NAME_RAW_CONTACT_ID, ContactsContract.Contacts.DISPLAY_NAME_PRIMARY}, null, null, null)) {
            return row != null && row.moveToFirst() && (row.isNull(1) || row.getString(1).equals(name)) ? row.getLong(0) : 0;
        }
    }

    /** Every place this number or address is saved in the contact. */
    private static List<Uri> rows(ContentResolver resolver, long id, boolean isPhone, String value) {
        List<Uri> found = new ArrayList<>();
        try (Cursor row = resolver.query(Data.CONTENT_URI, new String[] {Data._ID, Data.DATA1}, Data.CONTACT_ID + " = ? AND " + Data.MIMETYPE + " = ?",
            new String[] {String.valueOf(id), isPhone ? Phone.CONTENT_ITEM_TYPE : Email.CONTENT_ITEM_TYPE}, null)) {
            while (row != null && row.moveToNext())
                if (!row.isNull(1) && key(isPhone, row.getString(1)).equals(key(isPhone, value))) found.add(ContentUris.withAppendedId(Data.CONTENT_URI, row.getLong(0)));
        }
        return found;
    }

    /** With raw 0, for the contact that the first change of the batch adds. */
    private static ContentProviderOperation.Builder insert(long raw, String type) {
        ContentProviderOperation.Builder row = ContentProviderOperation.newInsert(Data.CONTENT_URI).withValue(Data.MIMETYPE, type);
        return raw == 0 ? row.withValueBackReference(Data.RAW_CONTACT_ID, 0) : row.withValue(Data.RAW_CONTACT_ID, raw);
    }

    /** Where the phone's own contacts app would put a new contact. Null means only on the phone. */
    private static Account accountForNew(ContentResolver resolver) {
        if (Build.VERSION.SDK_INT >= 36) return RawContacts.DefaultAccount.getDefaultAccountForNewContacts(resolver).getAccount();
        try { return ContactsContract.Settings.getDefaultAccount(resolver); }
        catch (NoSuchMethodError | RuntimeException e) { return null; }
    }
}
