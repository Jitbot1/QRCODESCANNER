import fs from 'fs';
import path from 'path';

interface FirebaseAppletConfig {
  projectId: string;
  apiKey: string;
  firestoreDatabaseId?: string;
}

export interface FirestoreUserRecord {
  uid: string;
  email?: string;
  netid?: string;
  studentId?: string;
  role?: string;
  isPaidMember?: boolean;
  isDuePaying?: boolean;
  isNetIDVerified?: boolean;
  txstateVerified?: boolean;
  isVerified?: boolean;
}

export interface FirestoreEventRecord {
  id: string;
  title?: string;
  attendanceCode?: string;
  active?: boolean;
}

type FirestoreFieldValue = {
  stringValue?: string;
  booleanValue?: boolean;
  integerValue?: string;
  doubleValue?: number;
  nullValue?: unknown;
  mapValue?: { fields?: Record<string, FirestoreFieldValue> };
  arrayValue?: { values?: FirestoreFieldValue[] };
};

interface FirestoreDocPayload {
  name?: string;
  fields?: Record<string, FirestoreFieldValue>;
}

let cachedConfig: FirebaseAppletConfig | null = null;

function getFirebaseConfig(): FirebaseAppletConfig {
  if (cachedConfig) return cachedConfig;
  const cfgPath = path.resolve(process.cwd(), 'firebase-applet-config.json');
  const parsed = JSON.parse(fs.readFileSync(cfgPath, 'utf-8')) as FirebaseAppletConfig;
  cachedConfig = {
    projectId: parsed.projectId,
    apiKey: parsed.apiKey,
    firestoreDatabaseId: parsed.firestoreDatabaseId || '(default)',
  };
  return cachedConfig;
}

function decodeFirestoreValue(val: FirestoreFieldValue | undefined): unknown {
  if (!val) return undefined;
  if ('stringValue' in val) return val.stringValue;
  if ('booleanValue' in val) return val.booleanValue;
  if ('integerValue' in val) return Number(val.integerValue);
  if ('doubleValue' in val) return Number(val.doubleValue);
  if ('nullValue' in val) return null;
  if ('mapValue' in val && val.mapValue?.fields) {
    const out: Record<string, unknown> = {};
    for (const [k, v] of Object.entries(val.mapValue.fields)) {
      out[k] = decodeFirestoreValue(v);
    }
    return out;
  }
  if ('arrayValue' in val) {
    return (val.arrayValue?.values || []).map((v) => decodeFirestoreValue(v));
  }
  return undefined;
}

function decodeFirestoreDocument(doc: FirestoreDocPayload): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  const docId = doc.name ? doc.name.split('/').pop() : undefined;
  if (docId) out.id = docId;
  if (doc.fields) {
    for (const [key, value] of Object.entries(doc.fields)) {
      out[key] = decodeFirestoreValue(value);
    }
  }
  return out;
}

function getFirestoreRestBase(): { baseUrl: string; apiKey: string } {
  const cfg = getFirebaseConfig();
  const dbId = encodeURIComponent(cfg.firestoreDatabaseId || '(default)');
  return {
    baseUrl: `https://firestore.googleapis.com/v1/projects/${encodeURIComponent(
      cfg.projectId
    )}/databases/${dbId}/documents`,
    apiKey: cfg.apiKey,
  };
}

export async function fetchFirestoreDoc(
  collectionName: string,
  docId: string,
  idToken?: string
): Promise<Record<string, unknown> | null> {
  if (!docId || docId.includes('/') || docId.includes('..')) {
    return null;
  }
  const { baseUrl, apiKey } = getFirestoreRestBase();
  const url = `${baseUrl}/${encodeURIComponent(collectionName)}/${encodeURIComponent(
    docId
  )}?key=${encodeURIComponent(apiKey)}`;

  const headers: Record<string, string> = {};
  if (idToken) {
    headers.Authorization = `Bearer ${idToken}`;
  }

  const res = await fetch(url, { headers });
  if (res.status === 404) return null;
  if (!res.ok) {
    throw new Error(`Firestore read failed (${res.status}) for ${collectionName}/${docId}`);
  }
  const raw = await res.text();
  if (!raw.trim()) {
    return null;
  }
  const json = JSON.parse(raw) as FirestoreDocPayload;
  return decodeFirestoreDocument(json);
}

async function queryCollectionByStringField(
  collectionId: string,
  fieldPath: string,
  value: string,
  idToken?: string
): Promise<Record<string, unknown> | null> {
  const { baseUrl, apiKey } = getFirestoreRestBase();
  const url = `${baseUrl}:runQuery?key=${encodeURIComponent(apiKey)}`;

  const headers: Record<string, string> = {
    'Content-Type': 'application/json',
  };
  if (idToken) {
    headers.Authorization = `Bearer ${idToken}`;
  }

  const res = await fetch(url, {
    method: 'POST',
    headers,
    body: JSON.stringify({
      structuredQuery: {
        from: [{ collectionId }],
        where: {
          fieldFilter: {
            field: { fieldPath },
            op: 'EQUAL',
            value: { stringValue: value },
          },
        },
        limit: 1,
      },
    }),
  });

  if (!res.ok) {
    throw new Error(`Firestore query failed (${res.status}) on ${collectionId}`);
  }

  const raw = await res.text();
  if (!raw.trim()) {
    return null;
  }
  const rows = JSON.parse(raw) as Array<{ document?: FirestoreDocPayload }>;
  const firstDoc = rows.find((r) => r.document)?.document;
  return firstDoc ? decodeFirestoreDocument(firstDoc) : null;
}

export async function resolveMemberFromFirestore(
  memberKey: string,
  idToken?: string
): Promise<FirestoreUserRecord | null> {
  const cleanKey = memberKey.trim();
  if (!cleanKey) return null;

  // 1. Direct lookup by UID document ID
  const direct = await fetchFirestoreDoc('users', cleanKey, idToken);
  if (direct) {
    return {
      uid: String(direct.uid || direct.id || cleanKey),
      email: typeof direct.email === 'string' ? direct.email : undefined,
      netid: typeof direct.netid === 'string' ? direct.netid : undefined,
      studentId: typeof direct.studentId === 'string' ? direct.studentId : undefined,
      role: typeof direct.role === 'string' ? direct.role : undefined,
      isPaidMember: direct.isPaidMember === true,
      isDuePaying: direct.isDuePaying === true,
      isNetIDVerified: direct.isNetIDVerified === true,
      txstateVerified: direct.txstateVerified === true,
      isVerified: direct.isVerified === true,
    };
  }

  // 2. Fallback lookup by normalized netid, studentId, or email
  const lowerKey = cleanKey.toLowerCase();
  const byNetId =
    (await queryCollectionByStringField('users', 'netid', lowerKey, idToken)) ||
    (await queryCollectionByStringField('users', 'studentId', lowerKey, idToken)) ||
    (cleanKey.includes('@')
      ? await queryCollectionByStringField('users', 'email', lowerKey, idToken)
      : null);

  if (!byNetId) return null;

  return {
    uid: String(byNetId.uid || byNetId.id || ''),
    email: typeof byNetId.email === 'string' ? byNetId.email : undefined,
    netid: typeof byNetId.netid === 'string' ? byNetId.netid : undefined,
    studentId: typeof byNetId.studentId === 'string' ? byNetId.studentId : undefined,
    role: typeof byNetId.role === 'string' ? byNetId.role : undefined,
    isPaidMember: byNetId.isPaidMember === true,
    isDuePaying: byNetId.isDuePaying === true,
    isNetIDVerified: byNetId.isNetIDVerified === true,
    txstateVerified: byNetId.txstateVerified === true,
    isVerified: byNetId.isVerified === true,
  };
}

export async function resolveEventFromFirestore(
  eventId?: string,
  eventTitle?: string,
  idToken?: string
): Promise<FirestoreEventRecord | null> {
  if (eventId && eventId.trim()) {
    const direct = await fetchFirestoreDoc('events', eventId.trim(), idToken);
    if (direct) {
      return {
        id: String(direct.id || eventId.trim()),
        title: typeof direct.title === 'string' ? direct.title : undefined,
        attendanceCode:
          typeof direct.attendanceCode === 'string' ? direct.attendanceCode : undefined,
        active: direct.active !== false,
      };
    }
  }

  if (eventTitle && eventTitle.trim()) {
    const byTitle = await queryCollectionByStringField(
      'events',
      'title',
      eventTitle.trim(),
      idToken
    );
    if (byTitle) {
      return {
        id: String(byTitle.id || ''),
        title: typeof byTitle.title === 'string' ? byTitle.title : undefined,
        attendanceCode:
          typeof byTitle.attendanceCode === 'string' ? byTitle.attendanceCode : undefined,
        active: byTitle.active !== false,
      };
    }
  }

  return null;
}
