import crypto from 'node:crypto';

import { logger } from 'firebase-functions';
import { getStorage } from 'firebase-admin/storage';

import {
  FieldValue,
  Timestamp,
  getFirestore,
} from 'firebase-admin/firestore';
import {
  HttpsError,
  onCall,
} from 'firebase-functions/v2/https';

import {
  creditBalanceOf,
  hasActiveEntitlement,
  writeCreditLedgerEntry,
} from './services/billing_ledger.js';

const AUDIO_CREDIT_COST = 3;
const AUDIO_RATE_LIMIT_MS = 3000;
const PERSONAL_TEXT_MAX = 8000;

function requiredString(
  value,
  field,
  maxLength = 256,
) {
  const normalized =
    String(value ?? '').trim();

  if (!normalized) {
    throw new HttpsError(
      'invalid-argument',
      `${field} gerekli.`,
    );
  }

  if (
    normalized.length >
    maxLength
  ) {
    throw new HttpsError(
      'invalid-argument',
      `${field} çok uzun.`,
    );
  }

  return normalized;
}

function accessId(
  uid,
  subjectId,
  unitId,
  topicId,
  requestId,
) {
  return crypto
    .createHash('sha256')
    .update(
      [
        uid,
        subjectId,
        unitId,
        topicId,
        requestId,
      ].join(':'),
      'utf8',
    )
    .digest('hex');
}

function topicReference({
  db,
  subjectId,
  unitId,
  topicId,
}) {
  return db
    .collection('contentSubjects')
    .doc(subjectId)
    .collection('units')
    .doc(unitId)
    .collection('topics')
    .doc(topicId);
}

function validateTopicForAudio(
  topicSnapshot,
) {
  if (!topicSnapshot.exists) {
    throw new HttpsError(
      'not-found',
      'Sesli ders içeriği bulunamadı.',
    );
  }

  const data =
    topicSnapshot.data() ?? {};

  const contentStatus =
    String(
      data.contentStatus ?? '',
    )
      .trim()
      .toLowerCase();

  if (
    contentStatus !== 'published'
  ) {
    throw new HttpsError(
      'failed-precondition',
      'Bu ders henüz yayınlanmadı.',
    );
  }

  const narrationText =
    typeof data.narrationText ===
      'string'
      ? data.narrationText.trim()
      : '';

  if (!narrationText) {
    throw new HttpsError(
      'failed-precondition',
      'Bu dersin sesli özeti henüz hazır değil.',
    );
  }

  return data;
}

async function enforceAudioRateLimit({
  db,
  uid,
}) {
  const usageRef = db
    .collection('users')
    .doc(uid)
    .collection('audio_usage')
    .doc('authorize');

  await db.runTransaction(
    async (tx) => {
      const snapshot =
        await tx.get(usageRef);

      const data =
        snapshot.exists
          ? snapshot.data() ?? {}
          : {};

      const lastRequestAt =
        data.lastRequestAt;

      if (
        lastRequestAt instanceof
        Timestamp
      ) {
        const elapsed =
          Date.now() -
          lastRequestAt.toMillis();

        if (
          elapsed <
          AUDIO_RATE_LIMIT_MS
        ) {
          throw new HttpsError(
            'resource-exhausted',
            'Sesli ders isteği çok kısa süre önce gönderildi.',
            {
              reason:
                'rate_limited',

              retryAfterMs:
                AUDIO_RATE_LIMIT_MS -
                elapsed,
            },
          );
        }
      }

      tx.set(
        usageRef,
        {
          lastRequestAt:
            FieldValue
              .serverTimestamp(),

          updatedAt:
            FieldValue
              .serverTimestamp(),
        },
        {
          merge: true,
        },
      );
    },
  );
}

async function authorizeAudioCore(request) {
      const uid =
        request.auth?.uid;

      if (!uid) {
        throw new HttpsError(
          'unauthenticated',
          'Oturum açman gerekiyor.',
        );
      }

      const subjectId =
        requiredString(
          request.data?.subjectId,
          'subjectId',
        );

      const unitId =
        requiredString(
          request.data?.unitId,
          'unitId',
        );

      const topicId =
        requiredString(
          request.data?.topicId,
          'topicId',
        );

      const requestId =
        requiredString(
          request.data?.requestId,
          'requestId',
        );

      // 'personal': kullanicinin kendi notunu seslendirme (yalnizca cihaz sesi).
      const personal =
        request.data?.kind ===
        'personal';

      const db =
        getFirestore();

      const userRef =
        db.collection('users')
          .doc(uid);

      const topicRef =
        topicReference({
          db,
          subjectId,
          unitId,
          topicId,
        });

      const id =
        accessId(
          uid,
          subjectId,
          unitId,
          personal
            ? `p_${topicId}`
            : topicId,
          requestId,
        );

      const accessRef =
        userRef
          .collection('audio_access')
          .doc(id);

      // Kisisel not: metni sunucu okur; istemcinin gonderdigi metne guvenilmez.
      let personalText = '';
      let personalHash = '';

      if (personal) {
        const noteSnap =
          await userRef
            .collection('contentNotes')
            .doc(
              `${subjectId}__${unitId}__${topicId}`,
            )
            .get();

        personalText =
          String(
            noteSnap.data()
              ?.personalSummary ?? '',
          ).trim();

        if (!personalText) {
          throw new HttpsError(
            'failed-precondition',
            'Seslendirilecek bir notun yok.',
          );
        }

        if (
          personalText.length >
          PERSONAL_TEXT_MAX
        ) {
          throw new HttpsError(
            'invalid-argument',
            'Notun seslendirme için çok uzun.',
          );
        }

        personalHash =
          crypto
            .createHash('sha256')
            .update(
              personalText,
              'utf8',
            )
            .digest('hex')
            .slice(0, 16);
      }

      const attach = (result) =>
        personal
          ? {
              ...result,
              personalText,
            }
          : result;

      // Kalici kilit: kullanici + konu (+ kisisel notta metin ozeti) basina tek belge.
      const unlockRef =
        userRef
          .collection('audio_unlocks')
          .doc(
            personal
              ? `p__${subjectId}__${unitId}__${topicId}__${personalHash}`
              : `${subjectId}__${unitId}__${topicId}`,
          );

      /*
       * Önce aynı requestId'nin replay olup
       * olmadığını kontrol ediyoruz.
       *
       * Network retry aynı requestId ile gelirse
       * rate-limit'e takılmadan eski sonucu döner.
       */
      const existingAccess =
        await accessRef.get();

      if (existingAccess.exists) {
        const existing =
          existingAccess.data() ?? {};

        return attach({
          ok: true,
          replay: true,

          premium:
            existing.premium === true,

          creditCost:
            Number(
              existing.creditCost ?? 0,
            ),

          creditBalance:
            Number(
              existing.creditBalance ?? 0,
            ),
        });
      }

      await enforceAudioRateLimit({
        db,
        uid,
      });

      /*
       * Client lessonId üretip rastgele kredi
       * işlemi oluşturamasın diye gerçek content
       * belgesini server doğruluyor.
       */
      if (!personal) {
        const topicSnapshot =
          await topicRef.get();

        validateTopicForAudio(
          topicSnapshot,
        );
      }

      return db.runTransaction(
        async (tx) => {
          const [
            userSnap,
            accessSnap,
            unlockSnap,
          ] = await Promise.all([
            tx.get(userRef),
            tx.get(accessRef),
            tx.get(unlockRef),
          ]);

          /*
           * İlk replay kontrolü ile transaction
           * arasındaki yarış durumuna karşı ikinci
           * idempotency kontrolü.
           */
          if (accessSnap.exists) {
            const existing =
              accessSnap.data() ?? {};

            return attach({
              ok: true,
              replay: true,

              premium:
                existing.premium ===
                true,

              creditCost:
                Number(
                  existing.creditCost ??
                    0,
                ),

              creditBalance:
                Number(
                  existing
                    .creditBalance ??
                    0,
                ),
            });
          }

          if (!userSnap.exists) {
            throw new HttpsError(
              'failed-precondition',
              'Kullanıcı profili bulunamadı.',
            );
          }

          const userData =
            userSnap.data() ?? {};

          const premium =
            hasActiveEntitlement(
              userData,
            );

          const balanceBefore =
            creditBalanceOf(
              userData,
            );

          // Bu konunun kilidi daha once kredi ile acildiysa tekrar kredi kesilmez.
          const alreadyUnlocked =
            unlockSnap.exists;

          const creditCost =
            premium || alreadyUnlocked
              ? 0
              : AUDIO_CREDIT_COST;

          if (
            !premium &&
            !alreadyUnlocked &&
            balanceBefore <
              AUDIO_CREDIT_COST
          ) {
            throw new HttpsError(
              'resource-exhausted',
              'Bu dersi dinlemek için 3 kredi gerekiyor.',
              {
                reason:
                  'insufficient_credits',

                creditBalance:
                  balanceBefore,

                creditCost:
                  AUDIO_CREDIT_COST,
              },
            );
          }

          const balanceAfter =
            balanceBefore -
            creditCost;

          if (creditCost > 0) {
            tx.set(
              userRef,
              {
                creditBalance:
                  balanceAfter,

                updatedAt:
                  FieldValue
                    .serverTimestamp(),
              },
              {
                merge: true,
              },
            );

            writeCreditLedgerEntry(
              tx,
              {
                userRef,

                entryId:
                  `audio_${id}`,

                type:
                  'audio_lesson',

                amount:
                  -creditCost,

                balanceBefore,
                balanceAfter,

                source:
                  'content_audio',

                referenceId:
                  topicId,

                metadata: {
                  subjectId,
                  unitId,
                  topicId,
                  requestId,
                  kind: personal
                    ? 'personal'
                    : 'lesson',
                },
              },
            );
          }

          if (creditCost > 0) {
            tx.set(unlockRef, {
              subjectId,
              unitId,
              topicId,
              unlockedAt:
                FieldValue.serverTimestamp(),
              creditCost,
            });
          }

          tx.create(
            accessRef,
            {
              subjectId,
              unitId,
              topicId,
              requestId,
              premium,
              creditCost,

              creditBalance:
                balanceAfter,

              createdAt:
                Timestamp.now(),
            },
          );

          return attach({
            ok: true,
            replay: false,
            premium,
            unlocked: alreadyUnlocked,
            creditCost,

            creditBalance:
              balanceAfter,
          });
        },
      );
}

const AUDIO_URL_TTL_MS = 60 * 60 * 1000;
const SAFE_ID = /^[A-Za-z0-9_-]{1,128}$/;

/*
 * Ses dosyaları Storage'da audio/{subjectId}/{unitId}/{topicId}.mp3
 * yolunda tutulur ve istemciye doğrudan açılmaz. Kredi/premium kontrolü
 * geçildikten sonra kısa ömürlü imzalı bağlantı verilir. Dosya yoksa ya da
 * imzalama başarısızsa null döner; istemci cihaz sesine (TTS) düşer.
 */
async function resolveAudioUrl({ subjectId, unitId, topicId }) {
  if (![subjectId, unitId, topicId].every((id) => SAFE_ID.test(id))) {
    return null;
  }

  try {
    const file = getStorage()
      .bucket()
      .file(`audio/${subjectId}/${unitId}/${topicId}.mp3`);

    const [exists] = await file.exists();
    if (!exists) return null;

    const [url] = await file.getSignedUrl({
      version: 'v4',
      action: 'read',
      expires: Date.now() + AUDIO_URL_TTL_MS,
    });

    return url;
  } catch (error) {
    logger.warn('audio signed url failed', {
      subjectId,
      unitId,
      topicId,
      error: String(error?.message ?? error),
    });
    return null;
  }
}

export const authorizeAudioLessonHandler = onCall(
  {
    region: 'europe-west1',
    timeoutSeconds: 30,
    memory: '256MiB',
    maxInstances: 20,
    concurrency: 20,
  },
  async (request) => {
    const result = await authorizeAudioCore(request);

    if (request.data?.kind === 'personal') {
      return { ...result, audioUrl: null };
    }

    const audioUrl = await resolveAudioUrl({
      subjectId: String(request.data?.subjectId ?? '').trim(),
      unitId: String(request.data?.unitId ?? '').trim(),
      topicId: String(request.data?.topicId ?? '').trim(),
    });

    return { ...result, audioUrl };
  },
);
