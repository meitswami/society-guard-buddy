import Swal from 'sweetalert2';
import { joinFlat, loginErrorKey, type JoinDetails, type ResidentLoginResult } from '@/lib/appLogin';
import { isRestrictedMemberCategory } from '@/lib/memberCategories';
import { getSwalThemeColors, confirmAction } from '@/lib/swal';

export type ResidentLoginPayload = {
  id: string;
  name: string;
  phone: string;
  flatId: string;
  flatNumber: string;
  societyId: string;
  openFamilyTab?: boolean;
};

export function normalizeLoginPhone(phone: string): string {
  const d = phone.replace(/\D/g, '');
  return d.length <= 10 ? d : d.slice(-10);
}

function swalBase() {
  const theme = getSwalThemeColors();
  return {
    background: theme.background,
    color: theme.color,
    confirmButtonColor: theme.confirmButtonColor,
    cancelButtonColor: theme.cancelButtonColor,
    customClass: { popup: 'rounded-2xl' },
  };
}

const RELATION_OPTIONS_HTML = `
  <optgroup label="Household">
    <option value="owner">Owner</option>
    <option value="spouse">Spouse</option>
    <option value="son">Son</option>
    <option value="daughter">Daughter</option>
    <option value="father">Father</option>
    <option value="mother">Mother</option>
    <option value="family">Family</option>
    <option value="tenant">Tenant</option>
    <option value="other">Other</option>
  </optgroup>
  <optgroup label="Staff / service">
    <option value="cook">Cook</option>
    <option value="maid">Maid</option>
    <option value="washerman">Washerman</option>
    <option value="newspaper">Newspaper</option>
    <option value="driver">Driver</option>
  </optgroup>
`;

async function readFileAsDataUrl(file: File): Promise<string> {
  return new Promise((resolve, reject) => {
    const r = new FileReader();
    r.onloadend = () => resolve(String(r.result ?? ''));
    r.onerror = () => reject(new Error('read'));
    r.readAsDataURL(file);
  });
}

/** First-time primary for an empty flat: name + optional gender. */
async function swalFirstPrimaryName(t: (k: string) => string): Promise<{ name: string; gender: string } | null> {
  const result = await Swal.fire({
    ...swalBase(),
    title: t('login.onboard.firstPrimaryTitle'),
    html: `
      <p class="text-sm text-left mb-3 opacity-90">${t('login.onboard.firstPrimaryBody')}</p>
      <input id="sgb-onb-name" class="swal2-input" placeholder="${t('login.onboard.fullName')}" maxlength="120" />
      <select id="sgb-onb-gender" class="swal2-input" style="margin-top:8px">
        <option value="">${t('login.onboard.genderOptional')}</option>
        <option value="Male">Male</option>
        <option value="Female">Female</option>
        <option value="Other">Other</option>
      </select>
    `,
    focusConfirm: false,
    showCancelButton: true,
    confirmButtonText: t('common.save'),
    cancelButtonText: t('common.cancel'),
    preConfirm: () => {
      const name = (document.getElementById('sgb-onb-name') as HTMLInputElement)?.value?.trim() ?? '';
      if (!name) {
        Swal.showValidationMessage(t('login.onboard.nameRequired'));
        return false;
      }
      const gender = (document.getElementById('sgb-onb-gender') as HTMLSelectElement)?.value ?? '';
      return { name, gender };
    },
  });
  if (!result.isConfirmed || !result.value) return null;
  return result.value as { name: string; gender: string };
}

async function swalNewHouseholdMember(t: (k: string) => string): Promise<{
  name: string;
  relation: string;
  gender: string;
  idPhotoFront?: string;
  idPhotoBack?: string;
  policeVerification?: string;
} | null> {
  const result = await Swal.fire({
    ...swalBase(),
    title: t('login.onboard.newMemberTitle'),
    html: `
      <p class="text-sm text-left mb-2 opacity-90">${t('login.onboard.newMemberBody')}</p>
      <input id="sgb-nm-name" class="swal2-input" placeholder="${t('login.onboard.fullName')}" />
      <select id="sgb-nm-relation" class="swal2-input" style="margin-top:8px">${RELATION_OPTIONS_HTML}</select>
      <select id="sgb-nm-gender" class="swal2-input" style="margin-top:8px">
        <option value="">${t('login.onboard.selectGender')}</option>
        <option value="Male">Male</option>
        <option value="Female">Female</option>
        <option value="Other">Other</option>
      </select>
    `,
    focusConfirm: false,
    showCancelButton: true,
    confirmButtonText: t('common.save'),
    cancelButtonText: t('common.cancel'),
    preConfirm: () => {
      const name = (document.getElementById('sgb-nm-name') as HTMLInputElement)?.value?.trim() ?? '';
      const relation = (document.getElementById('sgb-nm-relation') as HTMLSelectElement)?.value ?? '';
      const gender = (document.getElementById('sgb-nm-gender') as HTMLSelectElement)?.value ?? '';
      if (!name) {
        Swal.showValidationMessage(t('login.onboard.nameRequired'));
        return false;
      }
      if (!relation) {
        Swal.showValidationMessage(t('login.onboard.relationRequired'));
        return false;
      }
      if (!gender) {
        Swal.showValidationMessage(t('login.onboard.genderRequired'));
        return false;
      }
      return { name, relation, gender };
    },
  });
  if (!result.isConfirmed || !result.value) return null;
  const base = result.value as { name: string; relation: string; gender: string };
  if (!isRestrictedMemberCategory(base.relation)) return { ...base };

  const staff = await Swal.fire({
    ...swalBase(),
    title: t('login.onboard.staffExtraTitle'),
    html: `
      <p class="text-xs text-left mb-2 opacity-90">${t('login.onboard.staffExtraBody')}</p>
      <label class="text-xs block text-left mb-1">${t('login.onboard.idFront')}</label>
      <input type="file" id="sgb-nm-idf" accept="image/*" class="swal2-file" />
      <label class="text-xs block text-left mt-2 mb-1">${t('login.onboard.idBackOptional')}</label>
      <input type="file" id="sgb-nm-idb" accept="image/*" class="swal2-file" />
      <select id="sgb-nm-police" class="swal2-input" style="margin-top:8px">
        <option value="pending">Police: Pending</option>
        <option value="submitted">Police: Submitted</option>
        <option value="verified">Police: Verified</option>
      </select>
    `,
    focusConfirm: false,
    showCancelButton: true,
    confirmButtonText: t('common.save'),
    cancelButtonText: t('common.cancel'),
    preConfirm: async () => {
      const fin = (document.getElementById('sgb-nm-idf') as HTMLInputElement)?.files?.[0];
      if (!fin) {
        Swal.showValidationMessage(t('login.onboard.idFrontRequired'));
        return false;
      }
      const fb = (document.getElementById('sgb-nm-idb') as HTMLInputElement)?.files?.[0];
      const idPhotoFront = await readFileAsDataUrl(fin);
      const idPhotoBack = fb ? await readFileAsDataUrl(fb) : '';
      const policeVerification = (document.getElementById('sgb-nm-police') as HTMLSelectElement)?.value ?? 'pending';
      return { idPhotoFront, idPhotoBack, policeVerification };
    },
  });
  if (!staff.isConfirmed || !staff.value) return null;
  const extra = staff.value as { idPhotoFront: string; idPhotoBack: string; policeVerification: string };
  return { ...base, ...extra };
}

/**
 * Finishes a resident login. Asks a phone that is new on the flat for its name and relation, and
 * lets the database add the household member and the login. Returns null when the person stops or
 * cannot log in; a message has been shown then, or is returned through `onError`.
 */
export async function finishResidentLogin(
  result: ResidentLoginResult,
  t: (key: string) => string,
  onError: (message: string) => void,
): Promise<ResidentLoginPayload | null> {
  let current = result;
  let firstLogin = false;

  if (current.status === 'new_household_member' && current.step) {
    let step = current.step;
    if (step === 'no_primary') {
      await Swal.fire({ ...swalBase(), icon: 'error', title: t('login.onboard.noPrimaryTitle'), text: t('login.onboard.noPrimaryBody') });
      return null;
    }
    if (step === 'claim_primary') {
      const isPrimary = await confirmAction(
        t('login.onboard.claimPrimaryTitle').replace('{name}', current.name ?? ''),
        t('login.onboard.claimPrimaryBody'),
        t('swal.yes'),
        t('swal.no'),
      );
      if (!isPrimary) step = 'new_member';
    }
    let details: JoinDetails = {};
    if (step === 'first_primary') {
      const first = await swalFirstPrimaryName(t);
      if (!first) return null;
      details = { p_name: first.name, p_gender: first.gender };
      firstLogin = true;
    } else if (step === 'new_member') {
      const member = await swalNewHouseholdMember(t);
      if (!member) return null;
      details = {
        p_name: member.name,
        p_gender: member.gender,
        p_relation: member.relation,
        p_id_front: member.idPhotoFront,
        p_id_back: member.idPhotoBack,
        p_police: member.policeVerification,
      };
    }
    current = await joinFlat(step, details);
    if (current.status !== 'ok' && current.status !== 'staff_no_app') {
      await Swal.fire({ ...swalBase(), icon: 'error', title: t('login.onboard.saveFailed') });
      return null;
    }
  }

  if (current.status === 'staff_no_app') {
    await Swal.fire({ ...swalBase(), icon: 'info', title: t('login.onboard.staffNoAppTitle'), text: t('login.onboard.staffNoAppBody') });
    return null;
  }
  if (current.status !== 'ok') {
    onError(t(loginErrorKey(current.status)));
    return null;
  }
  const row = current.row;
  return {
    id: row.id,
    name: row.name,
    phone: row.phone,
    flatId: row.flat_id,
    flatNumber: row.flat_number,
    societyId: row.society_id,
    ...(firstLogin ? { openFamilyTab: true } : {}),
  };
}
