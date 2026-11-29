create function public.assess_ingredient_supplier_variant(
  p_business_id uuid, p_ingredient_id uuid, p_variant_id uuid,
  p_actor_id uuid, p_actor_email text, p_expected_updated_at timestamptz
) returns timestamptz
language plpgsql
set search_path = ''
as $$
declare
  v_ingredient public.ingredients%rowtype;
  v_variant public.ingredient_supplier_variants%rowtype;
  v_display_name text;
  v_supplier_name text;
  v_profiles jsonb;
  v_key text;
  v_profile jsonb;
  v_other_variant_count integer;
  v_reviewed_at timestamptz;
begin
  select display_name into v_display_name from public.user_businesses
    where business_id = p_business_id and user_id = p_actor_id and role in ('owner', 'manager')
    for share;
  if not found then raise exception 'Owner or manager required' using errcode = '42501'; end if;

  select * into v_ingredient from public.ingredients
    where id = p_ingredient_id and business_id = p_business_id for update;
  if not found or coalesce(v_ingredient.status::text, '') not in ('active', 'review') then
    raise exception 'Ingredient is unavailable for review' using errcode = '40001';
  end if;

  select * into v_variant from public.ingredient_supplier_variants
    where id = p_variant_id and ingredient_id = p_ingredient_id and business_id = p_business_id for update;
  if not found or v_variant.updated_at is distinct from p_expected_updated_at then
    raise exception 'The supplier variant changed' using errcode = '40001';
  end if;

  select name into strict v_supplier_name from public.suppliers
    where id = v_variant.supplier_id and business_id = p_business_id;
  v_profiles := coalesce(v_ingredient.supplier_profiles, '{}'::jsonb);

  -- Older records use a supplier-name key. Match it only when one variant
  -- from that supplier exists, and never write over conflicting safety data.
  select count(*) into v_other_variant_count from public.ingredient_supplier_variants
    where business_id = p_business_id and ingredient_id = p_ingredient_id
      and supplier_id = v_variant.supplier_id and id <> p_variant_id;
  for v_key, v_profile in select key, value from jsonb_each(v_profiles) loop
    if v_key = p_variant_id::text or v_profile ->> 'variant_id' = p_variant_id::text
      or (nullif(v_profile ->> 'variant_id', '') is null and (
        v_profile ->> 'supplier_id' = v_variant.supplier_id::text
        or lower(btrim(coalesce(v_profile ->> 'supplier_name', v_key))) = lower(btrim(v_supplier_name))
      ))
    then
      if (nullif(v_profile ->> 'variant_id', '') is null and v_key <> p_variant_id::text and v_other_variant_count > 0)
        or v_profile -> 'allergen_warnings' is distinct from v_variant.allergen_warnings
        or coalesce(v_profile -> 'certifications', '[]'::jsonb) is distinct from to_jsonb(v_variant.certifications)
        or coalesce(v_profile ->> 'brand', '') is distinct from coalesce(v_variant.brand, '')
      then
        raise exception 'Conflicting supplier records' using errcode = '40001';
      end if;
      v_profiles := v_profiles - v_key;
    end if;
  end loop;

  v_reviewed_at := clock_timestamp();
  update public.ingredient_supplier_variants
    set assessment_status = 'assessed', last_reviewed_at = v_reviewed_at, updated_at = v_reviewed_at
    where id = p_variant_id;

  update public.ingredients set updated_at = v_reviewed_at, supplier_profiles = v_profiles || jsonb_build_object(
    p_variant_id::text, jsonb_build_object(
      'variant_id', p_variant_id, 'supplier_id', v_variant.supplier_id, 'supplier_name', v_supplier_name,
      'brand', v_variant.brand, 'allergen_warnings', v_variant.allergen_warnings, 'certifications', v_variant.certifications,
      'notes', v_variant.notes, 'assessment_status', 'assessed', 'last_reviewed_at', v_reviewed_at
    )
  ) where id = p_ingredient_id;

  insert into public.audit_log (
    business_id, entity_type, entity_id, entity_name, action, changes, changed_by, changed_by_email, changed_by_name
  ) values (
    p_business_id, 'ingredient', p_ingredient_id, v_ingredient.name, 'updated',
    jsonb_build_array(jsonb_build_object(
      'field', 'supplier_assessment:' || p_variant_id::text,
      'label', 'Supplier assessment · ' || concat_ws(' / ', v_supplier_name, nullif(v_variant.brand, '')),
      'from', case when v_variant.assessment_status = 'assessed' then 'Assessed' else 'Needs review' end,
      'to', 'Assessed · ' || to_char(v_reviewed_at at time zone 'UTC', 'YYYY-MM-DD HH24:MI:SS') || ' UTC'
    )),
    p_actor_id, p_actor_email, v_display_name
  );

  return v_reviewed_at;
end;
$$;

revoke all on function public.assess_ingredient_supplier_variant(uuid, uuid, uuid, uuid, text, timestamptz)
  from public, anon, authenticated;
grant execute on function public.assess_ingredient_supplier_variant(uuid, uuid, uuid, uuid, text, timestamptz)
  to service_role;

-- Normal edits use the same ingredient lock so they cannot partially replace
-- the two representations while a review is being recorded.
create function public.save_ingredient_with_supplier_variants(
  p_business_id uuid, p_ingredient_id uuid, p_actor_id uuid,
  p_expected_updated_at timestamptz, p_ingredient jsonb
) returns jsonb
language plpgsql
set search_path = ''
as $$
declare
  v_ingredient public.ingredients%rowtype;
  v_changes public.ingredients%rowtype;
  v_requested public.ingredient_supplier_variants%rowtype;
  v_variant public.ingredient_supplier_variants%rowtype;
  v_profile jsonb;
  v_profiles jsonb := '{}'::jsonb;
  v_supplier_name text;
  v_keep_review boolean;
  v_now timestamptz;
begin
  perform 1 from public.user_businesses where business_id = p_business_id and user_id = p_actor_id for share;
  if not found then raise exception 'Business membership required' using errcode = '42501'; end if;

  select * into v_ingredient from public.ingredients
    where id = p_ingredient_id and business_id = p_business_id for update;
  if not found or v_ingredient.updated_at is distinct from p_expected_updated_at then
    raise exception 'The ingredient changed' using errcode = '40001';
  end if;

  v_now := clock_timestamp();
  v_changes := jsonb_populate_record(null::public.ingredients, p_ingredient);
  for v_profile in select value from jsonb_each(v_changes.supplier_profiles) loop
    v_requested := jsonb_populate_record(null::public.ingredient_supplier_variants, v_profile);
    select name into v_supplier_name from public.suppliers
      where id = v_requested.supplier_id and business_id = p_business_id for share;
    if not found then raise exception 'Supplier not found' using errcode = '22023'; end if;

    select * into v_variant from public.ingredient_supplier_variants
      where id = nullif(v_profile ->> 'variant_id', '')::uuid
        and ingredient_id = p_ingredient_id and business_id = p_business_id for update;

    if found then
      v_keep_review := v_variant.supplier_id = v_requested.supplier_id
        and v_variant.brand is not distinct from v_requested.brand
        and v_variant.allergen_warnings = v_requested.allergen_warnings
        and v_variant.certifications @> v_requested.certifications
        and v_variant.certifications <@ v_requested.certifications;
      update public.ingredient_supplier_variants set
        supplier_id = v_requested.supplier_id,
        brand = v_requested.brand,
        allergen_warnings = v_requested.allergen_warnings,
        certifications = v_requested.certifications,
        notes = v_requested.notes,
        assessment_status = case when v_keep_review then assessment_status else 'needs_review' end,
        last_reviewed_at = case when v_keep_review then last_reviewed_at end,
        updated_at = v_now
      where id = v_variant.id returning * into v_variant;
    else
      insert into public.ingredient_supplier_variants (
        business_id, ingredient_id, supplier_id, brand, allergen_warnings, certifications, notes, created_by, updated_at
      ) values (
        p_business_id, p_ingredient_id, v_requested.supplier_id, v_requested.brand,
        v_requested.allergen_warnings, v_requested.certifications, v_requested.notes, p_actor_id, v_now
      ) returning * into v_variant;
    end if;

    if v_profiles ? v_variant.id::text then
      raise exception 'Duplicate supplier variant' using errcode = '22023';
    end if;

    v_profiles := v_profiles || jsonb_build_object(v_variant.id::text,
      jsonb_build_object('variant_id', v_variant.id, 'supplier_id', v_variant.supplier_id, 'supplier_name', v_supplier_name,
        'brand', v_variant.brand, 'allergen_warnings', v_variant.allergen_warnings, 'certifications', v_variant.certifications,
        'notes', v_variant.notes, 'assessment_status', v_variant.assessment_status, 'last_reviewed_at', v_variant.last_reviewed_at));
  end loop;

  delete from public.ingredient_supplier_variants where business_id = p_business_id and ingredient_id = p_ingredient_id
    and not (v_profiles ? id::text);

  update public.ingredients set
    status = v_changes.status, name = v_changes.name, description = v_changes.description,
    category = v_changes.category, subcategory = v_changes.subcategory,
    allergen_warnings = v_changes.allergen_warnings, suppliers = v_changes.suppliers, certifications = v_changes.certifications,
    preferred_review_months = v_changes.preferred_review_months, supplier_profiles = v_profiles, updated_at = v_now
  where id = p_ingredient_id returning * into v_ingredient;
  return to_jsonb(v_ingredient);
end;
$$;

revoke all on function public.save_ingredient_with_supplier_variants(uuid, uuid, uuid, timestamptz, jsonb)
  from public, anon, authenticated;
grant execute on function public.save_ingredient_with_supplier_variants(uuid, uuid, uuid, timestamptz, jsonb)
  to service_role;
