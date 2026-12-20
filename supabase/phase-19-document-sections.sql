-- PixelForge: optional custom section labels inside a published document category.
-- Existing published documents remain valid and are shown under "All sections".
alter table public.pixel_forge_published_documents
  add column if not exists subcategory text not null default '';

alter table public.pixel_forge_published_documents
  drop constraint if exists pixel_forge_published_documents_subcategory_length_check;
alter table public.pixel_forge_published_documents
  add constraint pixel_forge_published_documents_subcategory_length_check
  check (char_length(subcategory) <= 60);

create index if not exists pixel_forge_published_documents_category_subcategory_idx
  on public.pixel_forge_published_documents (category, subcategory, published);

comment on column public.pixel_forge_published_documents.subcategory is
  'Optional admin-defined section within the main category, such as Police, CTET, or Bank.';
