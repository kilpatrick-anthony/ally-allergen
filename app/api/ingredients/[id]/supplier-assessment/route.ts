import { NextRequest, NextResponse } from 'next/server'
import { cookies } from 'next/headers'
import { jwtVerify } from 'jose'
import { getJwtSecret } from '@/lib/auth'
import { createServiceClient } from '@/lib/supabase/server'
import { isAllergenAssessmentComplete } from '@/lib/allergen-assessment'

export async function POST(request: NextRequest, { params }: { params: Promise<{ id: string }> }) {
  const token = (await cookies()).get('auth-token')?.value
  const session = token && await jwtVerify(token, getJwtSecret()).catch(() => null)
  const actor = session && session.payload.userId
  if (typeof actor !== 'string') return NextResponse.json({ error: 'Unauthorized' }, { status: 401 })

  const { id } = await params
  const body = await request.json().catch(() => null)
  const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
  if (body?.confirmed !== true || typeof body.variantId !== 'string' || !uuid.test(body.variantId) ||
      !uuid.test(id) || typeof body.revision !== 'string' || !Number.isFinite(Date.parse(body.revision))) {
    return NextResponse.json({ error: 'Confirm the supplier specification and provide a saved supplier variant.' }, { status: 400 })
  }

  const supabase = createServiceClient()
  const { data: membership } = await supabase.from('user_businesses')
    .select('business_id, role').eq('user_id', actor).single()
  if (!membership || !['owner', 'manager'].includes(membership.role)) {
    return NextResponse.json({ error: 'Only owners and managers can mark supplier variants as assessed.' }, { status: 403 })
  }

  const { data: variant, error: readError } = await supabase.from('ingredient_supplier_variants')
    .select('updated_at, allergen_warnings')
    .eq('business_id', membership.business_id).eq('ingredient_id', id).eq('id', body.variantId).maybeSingle()
  if (readError) return NextResponse.json({ error: 'Could not load the supplier variant.' }, { status: 500 })
  if (!variant) return NextResponse.json({ error: 'Supplier variant not found.' }, { status: 404 })
  if (variant.updated_at !== body.revision) {
    return NextResponse.json({ error: 'This supplier variant changed. Reload the ingredient and review it again.' }, { status: 409 })
  }
  if (!isAllergenAssessmentComplete(variant.allergen_warnings)) {
    return NextResponse.json({ error: 'Complete or reconcile the saved allergen answers before marking this variant as assessed.' }, { status: 409 })
  }

  const email = session && session.payload.email
  const { data, error } = await supabase.rpc('assess_ingredient_supplier_variant', {
    p_business_id: membership.business_id,
    p_ingredient_id: id,
    p_variant_id: body.variantId,
    p_actor_id: actor,
    p_actor_email: typeof email === 'string' ? email : null,
    p_expected_updated_at: variant.updated_at,
  })
  if (error) {
    if (error.code === '42501') return NextResponse.json({ error: 'Only owners and managers can mark supplier variants as assessed.' }, { status: 403 })
    if (error.code === '40001') return NextResponse.json({ error: 'The saved supplier records changed or are out of sync. Reload the ingredient, check the saved answers, and try again.' }, { status: 409 })
    console.error('Supplier assessment failed:', error)
    return NextResponse.json({ error: 'Could not save the supplier assessment.' }, { status: 500 })
  }
  return NextResponse.json({ reviewedAt: data })
}
