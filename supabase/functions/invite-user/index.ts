import 'jsr:@supabase/functions-js/edge-runtime.d.ts';
import { createClient } from 'jsr:@supabase/supabase-js@2';
import { buildCorsHeaders } from '../_shared/cors.ts';

const ALLOWED_ROLES = new Set([
  'owner',
  'admin',
  'manager',
  'accountant',
  'cashier',
  'sales',
  'warehouse',
  'viewer',
]);

function getCorsHeaders(req: Request) {
  return buildCorsHeaders(req.headers.get('Origin'), {
    methods: 'POST, OPTIONS',
  });
}

Deno.serve(async (req: Request) => {
  const cors = getCorsHeaders(req);

  // Handle CORS preflight
  if (req.method === 'OPTIONS') {
    return new Response('ok', { headers: cors });
  }

  try {
    const supabaseUrl = Deno.env.get('SUPABASE_URL')!;
    const supabaseServiceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;
    const supabaseAnonKey = Deno.env.get('SUPABASE_ANON_KEY')!;

    const authHeader = req.headers.get('Authorization');
    if (!authHeader) {
      return new Response(JSON.stringify({ error: 'Missing Authorization header' }), {
        status: 401,
        headers: { ...cors, 'Content-Type': 'application/json' },
      });
    }

    // 1. Initialize user client to verify who is making the request
    const userSupabase = createClient(supabaseUrl, supabaseAnonKey, {
      global: { headers: { Authorization: authHeader } },
    });

    const {
      data: { user },
      error: authError,
    } = await userSupabase.auth.getUser();
    if (authError || !user) {
      return new Response(JSON.stringify({ error: 'Unauthorized' }), {
        status: 401,
        headers: { ...cors, 'Content-Type': 'application/json' },
      });
    }

    // 2. Parse request body
    const bodyText = await req.text();
    if (!bodyText) {
      return new Response(JSON.stringify({ error: 'Request body is empty' }), {
        status: 400,
        headers: { ...cors, 'Content-Type': 'application/json' },
      });
    }

    let parsedBody: Record<string, unknown>;
    try {
      parsedBody = JSON.parse(bodyText) as Record<string, unknown>;
    } catch {
      return new Response(JSON.stringify({ error: 'Invalid JSON in request body' }), {
        status: 400,
        headers: { ...cors, 'Content-Type': 'application/json' },
      });
    }
    const { email, role, company_id, branch_id } = parsedBody as {
      email?: string;
      role?: string;
      company_id?: string;
      branch_id?: string | null;
    };

    if (!email || !role || !company_id) {
      return new Response(JSON.stringify({ error: 'Missing required fields' }), {
        status: 400,
        headers: { ...cors, 'Content-Type': 'application/json' },
      });
    }

    if (!ALLOWED_ROLES.has(String(role))) {
      return new Response(JSON.stringify({ error: 'Invalid role specified' }), {
        status: 400,
        headers: { ...cors, 'Content-Type': 'application/json' },
      });
    }

    // 3. Verify permissions (Is user owner, admin, or manager?)
    const { data: userRoles, error: roleError } = await userSupabase
      .from('user_company_roles')
      .select('role, branch_id')
      .eq('company_id', company_id)
      .eq('user_id', user.id);

    const rolePriority: Record<string, number> = { owner: 1, admin: 2, manager: 3 };
    const userRoleData = (userRoles ?? [])
      .slice()
      .sort((a, b) => (rolePriority[a.role] ?? 99) - (rolePriority[b.role] ?? 99))[0] ?? null;

    if (roleError || !userRoleData) {
      return new Response(
        JSON.stringify({ error: 'Forbidden: You do not belong to this company' }),
        {
          status: 403,
          headers: { ...cors, 'Content-Type': 'application/json' },
        }
      );
    }

    const callerRole = userRoleData.role;
    const callerBranch = userRoleData.branch_id;

    if (!['owner', 'admin', 'manager'].includes(callerRole)) {
      return new Response(
        JSON.stringify({ error: 'Forbidden: Only owners, admins, and managers can invite' }),
        {
          status: 403,
          headers: { ...cors, 'Content-Type': 'application/json' },
        }
      );
    }

    // Non-owners (admins and managers) cannot grant owner or admin privilege across company
    if (['owner', 'admin'].includes(role) && callerRole !== 'owner') {
      return new Response(
        JSON.stringify({
          error:
            'Forbidden: Only company owners can grant owner or admin roles',
        }),
        {
          status: 403,
          headers: { ...cors, 'Content-Type': 'application/json' },
        }
      );
    }

    if (callerBranch) {
      // Users assigned to a branch can ONLY invite to their own branch
      if (branch_id !== callerBranch) {
        return new Response(
          JSON.stringify({
            error: 'Forbidden: Branch managers can only invite users to their own branch',
          }),
          {
            status: 403,
            headers: { ...cors, 'Content-Type': 'application/json' },
          }
        );
      }
    } else if (branch_id) {
      const { data: targetBranch, error: branchErr } = await userSupabase
        .from('branches')
        .select('id')
        .eq('id', branch_id)
        .eq('company_id', company_id)
        .maybeSingle();

      if (branchErr || !targetBranch) {
        return new Response(
          JSON.stringify({ error: 'Invalid branch_id for this company' }),
          {
            status: 400,
            headers: { ...cors, 'Content-Type': 'application/json' },
          }
        );
      }
    }

    // Rate limiting: 20 invites per hour (fail-closed)
    const { data: isAllowed, error: rateError } = await userSupabase.rpc('check_rate_limit', {
      p_company_id: company_id,
      p_endpoint: 'invite-user',
      p_max_requests: 20,
      p_window_seconds: 3600,
    });

    if (rateError) {
      return new Response(
        JSON.stringify({ error: 'Rate limit service unavailable' }),
        {
          status: 503,
          headers: { ...cors, 'Content-Type': 'application/json' },
        }
      );
    }
    if (isAllowed !== true) {
      return new Response(
        JSON.stringify({ error: 'Too Many Requests: Invite rate limit exceeded' }),
        {
          status: 429,
          headers: { ...cors, 'Content-Type': 'application/json', 'Retry-After': '3600' },
        }
      );
    }

    // 4. Send the actual invitation via Supabase Auth Admin API
    const adminSupabase = createClient(supabaseUrl, supabaseServiceKey);

    const { data: inviteData, error: inviteError } =
      await adminSupabase.auth.admin.inviteUserByEmail(email, {
        data: {
          role: role,
          company_id: company_id,
          branch_id: branch_id || null,
        },
      });

    if (inviteError) {
      console.error('Error sending invite:', inviteError);
      return new Response(JSON.stringify({ error: inviteError.message }), {
        status: 500,
        headers: { ...cors, 'Content-Type': 'application/json' },
      });
    }

    // 5. Insert the record into the 'invitations' table so it shows up in the UI
    const { data: dbInviteData, error: dbInsertError } = await adminSupabase
      .from('invitations')
      .insert({
        email: email,
        role: role,
        company_id: company_id,
        branch_id: branch_id || null,
        created_by: user.id,
      })
      .select()
      .single();

    if (dbInsertError) {
      console.error('Error inserting invitation record:', dbInsertError);
      return new Response(
        JSON.stringify({ error: 'Invitation sent, but failed to record in database' }),
        {
          status: 500,
          headers: { ...cors, 'Content-Type': 'application/json' },
        }
      );
    }

    return new Response(JSON.stringify(dbInviteData), {
      status: 200,
      headers: { ...cors, 'Content-Type': 'application/json' },
    });
  } catch (e) {
    console.error('Unexpected error:', e);
    const errorMsg = e instanceof Error ? e.message : 'Unknown error';
    return new Response(JSON.stringify({ error: errorMsg }), {
      status: 500,
      headers: { ...getCorsHeaders(req), 'Content-Type': 'application/json' },
    });
  }
});
