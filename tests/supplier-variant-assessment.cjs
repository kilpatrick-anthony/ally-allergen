const { test } = require('node:test')
const assert = require('node:assert/strict')
const fs = require('node:fs')
const { createReviewDb, completeReview, uuid } = require('./helpers/quick-add-review-db.cjs')

test('supplier assessment updates both representations and the audit atomically', async () => {
  const db = await createReviewDb()
  try {
    await db.exec(`
      alter table ingredients add column subcategory text, add column updated_at timestamptz default now();
      alter table ingredient_supplier_variants add column brand text, add column updated_at timestamptz default now(),
        alter column assessment_status set default 'needs_review';
      alter table audit_log add column changed_by_email text, add column changed_by_name text;
    `)
    await db.exec(fs.readFileSync('supabase/migrations/20261129173000_assess_ingredient_supplier_variants.sql', 'utf8'))
    const business = uuid(1)
    const manager = uuid(4)
    const supplier = uuid(6)
    const ingredientId = uuid(10)
    const variantId = uuid(11)
    const warnings = { ...completeReview().allergen_warnings, peanuts: 'may_contain' }
    const profile = { supplier_name: 'Supplier', supplier_id: supplier, brand: 'Original', notes: 'Stock record',
      allergen_warnings: warnings, certifications: [], assessment_status: 'needs_review' }
    const revision = '2026-11-28T00:00:00Z'
    await db.query(`insert into ingredients (id,business_id,name,status,supplier_profiles,updated_at)
      values ($1,$2,'Bowl base','active',$3,$4)`, [ingredientId,business,{ Supplier: profile },revision])
    await db.query(`insert into ingredient_supplier_variants
      (id,business_id,ingredient_id,supplier_id,brand,allergen_warnings,certifications,notes,updated_at)
      values ($1,$2,$3,$4,'Original',$5,'{}','Stock record',$6)`, [variantId,business,ingredientId,supplier,warnings,revision])
    const approve = (actor, expected = revision) => db.query(
      'select assess_ingredient_supplier_variant($1,$2,$3,$4,$5,$6)::text as stamp',
      [business,ingredientId,variantId,actor,'manager@example.invalid',expected]
    )
    const read = async () => (await db.query(`select v.assessment_status, v.last_reviewed_at::text as reviewed,
      v.updated_at::text as revision, v.allergen_warnings, i.updated_at::text as ingredient_revision, i.supplier_profiles
      from ingredients i join ingredient_supplier_variants v on v.ingredient_id = i.id where v.id=$1`, [variantId])).rows[0]

    await assert.rejects(approve(uuid(3)), error => error.code === '42501')
    await assert.rejects(approve(uuid(7)), error => error.code === '42501')
    await assert.rejects(approve(manager, '2026-11-27T00:00:00Z'), error => error.code === '40001')
    await db.exec('alter table audit_log add constraint reject_audit_for_test check (false)')
    await assert.rejects(approve(manager), error => error.code === '23514')
    assert.equal((await read()).assessment_status, 'needs_review')
    assert.equal((await read()).supplier_profiles.Supplier.assessment_status, 'needs_review')
    await db.exec('alter table audit_log drop constraint reject_audit_for_test')

    await approve(manager)
    const approved = await read()
    assert.equal(approved.assessment_status, 'assessed')
    assert.equal(approved.supplier_profiles[variantId].assessment_status, 'assessed')
    assert.equal(approved.supplier_profiles.Supplier, undefined)
    assert.deepEqual(approved.allergen_warnings, warnings)
    assert.deepEqual(approved.supplier_profiles[variantId].allergen_warnings, warnings)
    assert.equal(Date.parse(approved.supplier_profiles[variantId].last_reviewed_at), Date.parse(approved.reviewed))
    assert.deepEqual((await db.query('select changed_by, changed_by_name from audit_log')).rows,
      [{ changed_by: manager, changed_by_name: 'Manager' }])

    const save = (variant, expected) => db.query(
      'select save_ingredient_with_supplier_variants($1,$2,$3,$4,$5)',
      [business,ingredientId,uuid(3),expected,{
        status: 'active', name: 'New bowl base name', category: '', subcategory: '', description: '',
        allergen_warnings: warnings, suppliers: ['Supplier'], certifications: [], preferred_review_months: 12,
        supplier_profiles: { [variantId]: { ...variant, variant_id: variantId } },
      }]
    )
    await assert.rejects(save(profile, revision), error => error.code === '40001')
    await save(profile, approved.ingredient_revision)
    const unchanged = await read()
    assert.equal(unchanged.assessment_status, 'assessed')
    assert.equal(unchanged.reviewed, approved.reviewed)
    await save({ ...profile, brand: 'Replacement', assessment_status: 'assessed', last_reviewed_at: approved.reviewed }, unchanged.ingredient_revision)
    const changed = await read()
    assert.equal(changed.assessment_status, 'needs_review')
    assert.equal(changed.reviewed, null)
    assert.equal(changed.supplier_profiles[variantId].assessment_status, 'needs_review')
    assert.equal(changed.supplier_profiles[variantId].brand, 'Replacement')
    await assert.rejects(approve(manager, unchanged.revision), error => error.code === '40001')
    const privileges = await db.query(`select has_function_privilege('authenticated',
      'assess_ingredient_supplier_variant(uuid,uuid,uuid,uuid,text,timestamptz)', 'execute') as allowed`)
    assert.equal(privileges.rows[0].allowed, false)
  } finally {
    await db.close()
  }
})
