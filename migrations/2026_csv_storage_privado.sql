-- Bucket privado para los CSV de entregas, que contienen datos personales.
-- Las lecturas y escrituras se hacen desde la API con la clave service_role;
-- el acceso de usuarios sigue validándose en los endpoints autenticados.
insert into storage.buckets (id, name, public, allowed_mime_types)
values ('csv-entregas', 'csv-entregas', false, array['text/csv'])
on conflict (id) do update
set public = false,
    allowed_mime_types = excluded.allowed_mime_types;
