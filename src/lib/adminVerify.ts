import { verifyPassword } from '@/lib/appLogin';

export async function verifyAdminPassword(adminId: string, password: string): Promise<boolean> {
  const trimmed = password.trim();
  return trimmed ? verifyPassword('admin', adminId, trimmed) : false;
}
