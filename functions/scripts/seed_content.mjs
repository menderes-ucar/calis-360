// starter_content.json -> Firestore (contentSubjects/{s}/units/{u}/topics/{t})
// Kullanim (functions klasorunden):
//   node scripts/seed_content.mjs ../assets/content/starter_content.json --dry     (sadece sayar)
//   node scripts/seed_content.mjs ../assets/content/starter_content.json           (yazar)
import fs from 'node:fs';
import { initializeApp, applicationDefault } from 'firebase-admin/app';
import { getFirestore } from 'firebase-admin/firestore';

const file = process.argv[2];
const dry = process.argv.includes('--dry');
if (!file) { console.error('Dosya yolu gerekli'); process.exit(1); }
const catalog = JSON.parse(fs.readFileSync(file, 'utf8'));

const writes = [];
for (const s of catalog.subjects ?? []) {
  const { units, ...subject } = s;
  writes.push([`contentSubjects/${s.id}`, subject]);
  for (const u of units ?? []) {
    const { topics, ...unit } = u;
    writes.push([`contentSubjects/${s.id}/units/${u.id}`, unit]);
    for (const t of topics ?? []) {
      writes.push([`contentSubjects/${s.id}/units/${u.id}/topics/${t.id}`, t]);
    }
  }
}
console.log(`Yazilacak belge: ${writes.length}`);
if (dry) process.exit(0);

initializeApp({ credential: applicationDefault(), projectId: 'zirve-eac97' });
const db = getFirestore();
for (let i = 0; i < writes.length; i += 400) {
  const batch = db.batch();
  for (const [path, data] of writes.slice(i, i + 400)) batch.set(db.doc(path), data, { merge: true });
  await batch.commit();
  console.log(`${Math.min(i + 400, writes.length)}/${writes.length}`);
}
console.log('BITTI');
