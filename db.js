// Tiny IndexedDB wrapper: "songs" (metadata) and "audio" (int16 buffers).
let dbp;
function open() {
  if (!dbp) {
    dbp = new Promise((resolve, reject) => {
      const r = indexedDB.open('yourbeat', 1);
      r.onupgradeneeded = () => {
        const db = r.result;
        db.createObjectStore('songs', { keyPath: 'id' });
        db.createObjectStore('audio');
      };
      r.onsuccess = () => resolve(r.result);
      r.onerror = () => reject(r.error);
    });
  }
  return dbp;
}

async function tx(store, mode, fn) {
  const db = await open();
  return new Promise((resolve, reject) => {
    const t = db.transaction(store, mode);
    const s = t.objectStore(store);
    let result;
    const req = fn(s);
    if (req) req.onsuccess = () => { result = req.result; };
    t.oncomplete = () => resolve(result);
    t.onerror = () => reject(t.error);
    t.onabort = () => reject(t.error || new Error('Storage aborted (is the phone out of space?)'));
  });
}

export const db = {
  songs: () => tx('songs', 'readonly', (s) => s.getAll()),
  getSong: (id) => tx('songs', 'readonly', (s) => s.get(id)),
  putSong: (song) => tx('songs', 'readwrite', (s) => s.put(song)),
  getAudio: (key) => tx('audio', 'readonly', (s) => s.get(key)),
  putAudio: (key, value) => tx('audio', 'readwrite', (s) => s.put(value, key)),
  async deleteSong(id) {
    await tx('songs', 'readwrite', (s) => s.delete(id));
    await tx('audio', 'readwrite', (s) => s.delete(IDBKeyRange.bound(id + ':', id + ':￿')));
  },
};
