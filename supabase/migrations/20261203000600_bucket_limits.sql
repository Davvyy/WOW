-- 사진 버킷 크기·형식 제한을 마이그레이션에도(리뷰 L-9).
-- 원래 버킷은 20261001000600_operator_rpc.sql 이 제한 없이 만들었고, 5 MiB·image/jpeg 제한은 supabase/config.toml(로컬)에만 있었다.
-- 앱은 긴 변 1,568 px JPEG 만 올린다(app supabase_api: contentType image/jpeg). storage 스키마가 없는 로컬 순수 Postgres 는 건너뛴다.
do $$
begin
  if exists (select 1 from information_schema.columns where table_schema = 'storage' and table_name = 'buckets'
             and column_name = 'allowed_mime_types') then
    update storage.buckets set file_size_limit = 5242880, allowed_mime_types = array['image/jpeg']
    where id = 'meal-photos';
  end if;
end $$;
