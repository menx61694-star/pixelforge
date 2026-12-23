-- PixelForge additive Telegram permission keys.
-- DRAFT ONLY: review against production before applying.
-- Adds only telegram.* permission keys and does not alter existing Drive/Vault rows.

begin;

insert into public.pixel_forge_role_permissions (role, permission, allowed) values
  ('admin',  'telegram.read',   true),
  ('admin',  'telegram.write',  true),
  ('admin',  'telegram.delete', true),
  ('admin',  'telegram.manage', true),
  ('editor', 'telegram.read',   true),
  ('editor', 'telegram.write',  true),
  ('editor', 'telegram.delete', false),
  ('editor', 'telegram.manage', false),
  ('viewer', 'telegram.read',   true),
  ('viewer', 'telegram.write',  false),
  ('viewer', 'telegram.delete', false),
  ('viewer', 'telegram.manage', false)
on conflict (role, permission) do nothing;

commit;
