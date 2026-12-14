import { localStorageAdapter } from './localStorage.adapter.js';
import { supabaseAdapter } from './supabase.adapter.js';

function shallowEqual(a, b) {
  try {
    return JSON.stringify(a) === JSON.stringify(b);
  } catch (_) {
    return false;
  }
}

const local = localStorageAdapter();
const remote = supabaseAdapter();

const USER_SCOPED_KEYS = [
  'corrections-data',
  'corrections-export-config-v1',
  'corrections-remarks-overrides-v1',
  'corrections-teacher-remarks-library-v1',
  'summary-assignment-order'
];

function ensureUserIsolation() {
  try {
    const currentUserId = window.currentUser?.id || '';
    if (!currentUserId) return;
    const lastUserId = localStorage.getItem('corrections-last-user-id') || '';
    if (lastUserId && lastUserId !== currentUserId) {
      console.log('[Store] Account switch detected, clearing previous user localStorage');
      USER_SCOPED_KEYS.forEach(k => localStorage.removeItem(k));
      if (typeof window.invalidateDashboardCache === 'function') {
        window.invalidateDashboardCache();
      }
    }
    localStorage.setItem('corrections-last-user-id', currentUserId);
  } catch (_) {}
}

export const store = {
  async load() {
    ensureUserIsolation();
    const localData = local.load();
    try {
      // Priorité au chargement distant pour éviter d'écraser des données plus récentes
      const remoteData = await remote.load();
      if (remoteData) {
        if (!shallowEqual(remoteData, localData)) {
          console.log('[Store] Remote data differs from local, updating local storage');
          local.save(remoteData);
        }
        return remoteData;
      }
    } catch (err) {
      console.warn('[Store] Remote load failed or timed out, falling back to local data', err);
    }
    return localData;
  },
  save(payload) {
    local.save(payload);
    Promise.resolve()
      .then(() => remote.save(payload))
      .catch(() => {});
  },
  saveHistory(studentId, assignmentId, snapshot) {
    if (remote.saveHistory) {
      remote.saveHistory(studentId, assignmentId, snapshot);
    }
  },
  async getLatestHistory(studentId, assignmentId) {
    if (remote.getLatestHistory) {
      return await remote.getLatestHistory(studentId, assignmentId);
    }
    return null;
  },
  async deleteHistory(historyId) {
    if (remote.deleteHistory) {
      await remote.deleteHistory(historyId);
    }
  },
  async getSharedClasses(onlyMine = false) {
    if (remote.getSharedClasses) {
      return await remote.getSharedClasses(onlyMine);
    }
    return [];
  },
  async getSharedClassStats() {
    if (remote.getSharedClassStats) {
      return await remote.getSharedClassStats();
    }
    return {};
  },
  async unsubscribeFromClass(className) {
    if (remote.unsubscribeFromClass) {
      await remote.unsubscribeFromClass(className);
    }
  },
  async subscribeToClass(className) {
    if (remote.subscribeToClass) {
      await remote.subscribeToClass(className);
    }
  },
  async deleteSharedClassData(className) {
    if (remote.deleteSharedClassData) {
      await remote.deleteSharedClassData(className);
    }
  },
  async getSharedStudents(className) {
    if (remote.getSharedStudents) {
      return await remote.getSharedStudents(className);
    }
    return [];
  },
  async getStudentById(studentId) {
    if (remote.getStudentById) {
      return await remote.getStudentById(studentId);
    }
    return null;
  },
  async archiveStudent(studentId) {
    if (remote.archiveStudent) {
      await remote.archiveStudent(studentId);
    }
  },
  async getActiveAcademicYears() {
    if (remote.getActiveAcademicYears) {
      return await remote.getActiveAcademicYears();
    }
    return [];
  },
  async getTrimesters(academicYearId = null) {
    if (remote.getTrimesters) {
      return await remote.getTrimesters(academicYearId);
    }
    return [];
  },
  get(key) {
    return local.get(key);
  },
  set(key, value) {
    local.set(key, value);
  }
};
