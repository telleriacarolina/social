
# Social

## All Your Social Worlds. One Place

Social is an all-in-one social networking platform designed to bring people, content, communities, and conversations together.

The platform aims to give identity-verified users one place to share photos, videos, written posts, discover interests, connect social accounts, exchange private and group messages, build communities, and develop meaningful connections.

Our goal is to create a secure, engaging, and user-centered social experience that brings together the most useful aspects of modern social platforms.

---

## Project Vision

Social aims to make online interaction more connected and meaningful by bringing multiple social experiences into one platform.

Instead of managing separate spaces for sharing content, discovering interests, messaging friends, and participating in communities, users will be able to access these experiences in one place.

Identity verification is intended to help establish trust while protecting users' personal and sensitive information.

## Planned Features

### User Accounts and Identity Verification

- User registration and authentication.
- Secure login and session management.
- Identity verification through a dedicated verification provider.
- Privacy-focused user profiles.
- Account settings and privacy controls.

### Social Feed and Content Sharing

- Share photos, videos, and written posts.
- Create and manage personal posts.
- Discover content from other users.
- Like, comment on, and interact with posts.
- Follow other users and build connections.

### Social Discovery

- Explore content based on interests.
- Discover users and communities.
- Connect and share links to supported external social platforms.
- Find new interests and meaningful connections.

### Private and Group Messaging

- One-to-one private conversations.
- Group messaging.
- Real-time messaging capabilities.
- Conversation and notification management.

### Communities

- Create and join communities.
- Participate in interest-based discussions.
- Manage community memberships.
- Build spaces around shared interests.

### Notifications

- Notifications for interactions and activity.
- New message notifications.
- Community updates.
- Account and security notifications.

### External Social Integrations

- Connect supported external social accounts.
- Share links to external content.
- Provide integration points for future platform connections.

---

## Technology Stack

The planned foundation uses the following technologies:

| Technology | Purpose |
| --- | --- |
| Next.js | Web application and routing |
| React | User interface |
| TypeScript | Type safety |
| Tailwind CSS | Styling and responsive design |
| shadcn/ui | Reusable interface components |
| Supabase | PostgreSQL database, authentication, storage, and realtime capabilities |
| Vercel | Application hosting and deployment |
| Zod | Data validation |
| Vitest | Testing |
| React Testing Library | Component testing |

The architecture will begin as a modular monolith, allowing features to remain organized and independently maintainable without introducing unnecessary service complexity.

---

## Security and Privacy

Security and privacy are foundational principles of this project.

Planned safeguards include:

- Secure authentication and session handling.
- Database access controls and Supabase Row Level Security (RLS).
- Server-side validation of sensitive operations.
- Secure handling of API keys and environment variables.
- Protection of private messages and user information.
- Privacy-focused identity verification.
- No public exposure of government identification documents or sensitive verification data.
- Secure authorization for external social account connections.

Privileged credentials, including Supabase service-role keys, must never be exposed in browser-accessible code or committed to the repository.

---

## Project Structure

The intended application structure will evolve as development progresses.

```text
social/
├── public/
├── src/
│   ├── app/
│   │   ├── (auth)/
│   │   ├── (social)/
│   │   ├── messages/
│   │   ├── communities/
│   │   ├── discover/
│   │   └── settings/
│   ├── components/
│   ├── features/
│   ├── lib/
│   ├── types/
│   └── styles/
├── supabase/
│   └── migrations/
├── tests/
├── .env.example
├── .gitignore
├── package.json
└── README.md
```

This is the proposed structure, not a claim that all directories and application modules have already been implemented.

---

## Environment Configuration

The project will use environment variables for local development and deployment configuration.

Create a local `.env.local` file using `.env.example` as a reference.

Expected variables include:

```dotenv
# Supabase
NEXT_PUBLIC_SUPABASE_URL=
NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY=
SUPABASE_SERVICE_ROLE_KEY=

# Application
NEXT_PUBLIC_APP_URL=
CRON_SECRET=

# Optional identity verification provider
IDENTITY_VERIFICATION_API_KEY=
```

Never commit `.env.local` or actual credentials to GitHub.

The Supabase service-role key and identity verification API key must remain server-side secrets.

---

## Development Roadmap

Development will proceed in stages:

- [ ] Establish the initial application foundation.
- [ ] Configure Supabase and database migrations.
- [ ] Implement authentication and account management.
- [ ] Build user profiles and privacy settings.
- [ ] Develop the social feed and content-sharing features.
- [ ] Implement follows, comments, and reactions.
- [ ] Build private and group messaging.
- [ ] Introduce communities and discovery.
- [ ] Implement notifications.
- [ ] Add external social account integrations.
- [ ] Integrate identity verification.
- [ ] Complete security testing and production readiness.
- [ ] Deploy and validate the application on Vercel.

---

## Development Status

### Foundation stage

The initial Next.js application foundation and Supabase authentication/database infrastructure have been implemented. The broader social networking features remain under development and should not be considered production-ready until their implementation and security validation are complete.

---

## Deployment

The application is designed to deploy to [Vercel](https://vercel.com/) using its native Next.js framework support.

### Vercel project settings

- Framework preset: Next.js (automatic detection).
- Root directory: repository root.
- Build command: `npm run build`.
- Install command: `npm ci` (Vercel may use its detected package-manager default).
- Output directory: leave the default; Next.js manages its own build output.
- Node.js: select `22.x` in Vercel Project Settings. The repository pins Node.js 22.x in `package.json` and `.nvmrc`; use this version for local development and deployments.

No custom `vercel.json` is required for a standard Next.js deployment.

### Environment variables

Configure these variables in Vercel for Preview and Production:

| Variable | Required now | Purpose |
| --- | --- | --- |
| `NEXT_PUBLIC_SUPABASE_URL` | Yes | Supabase project URL |
| `NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY` | Yes | Supabase publishable key |
| `SUPABASE_SERVICE_ROLE_KEY` | Yes | Supabase server-side credential for privileged operations |
| `CRON_SECRET` | Yes | Credential Vercel sends when invoking scheduled jobs |
| `RESEND_API_KEY` | Yes | Resend API key for sending password-change notifications |
| `RESEND_FROM_EMAIL` | Yes | Verified sender address for password-change notifications |

Only add additional privileged server-side credentials for optional features that require them. Never prefix secrets with `NEXT_PUBLIC_`.
Vercel automatically sends `CRON_SECRET` in the `Authorization` header for cron requests.

### Deployment verification

After deploying:

1. Confirm the Vercel deployment completes successfully.
2. Open the deployed application and verify the landing page loads.
3. Visit `/api/health` and confirm it returns HTTP 200 with a JSON status of `ok`.
4. Test Supabase authentication after the authentication interface is implemented.
5. Review Vercel deployment logs for runtime errors.

The `/api/health` endpoint is a basic application liveness check. It does not verify Supabase connectivity, database availability, or authentication functionality.

---

## Contributing

### Server-only application email (Resend)

The reusable `sendEmail({ to, subject, text })` helper in
`src/lib/email/index.ts` sends application email through Resend. Import it
only from trusted server application code. Its
`server-only` boundary prevents client imports; it is not a Server Action or
a public email endpoint.

Do not expose arbitrary recipients through a route or form. Callers must
authorize the business operation and choose the recipient server-side.

#### Resend account and API key setup

1. Create or sign in to your account at [Resend](https://resend.com/).
2. Add a sending domain in the Resend dashboard.
3. Publish the DNS records provided by Resend.
4. Wait until Resend confirms that the domain is verified.
5. Create an API key with permission to send email.
6. Store the key in a server-side environment variable.

Use a sender address belonging to your verified domain, for example:

`notifications@your-verified-domain.com`

This is an example only. It is not a configured or verified sender.

#### Local development setup

Add these entries to your untracked `.env.local` file:

```dotenv
RESEND_API_KEY=re_your_actual_api_key
RESEND_FROM_EMAIL=notifications@your-verified-domain.com
```

Replace the example values with your actual API key and verified sender
address.

Restart the local development server after changing environment variables.

Never commit `.env.local` or actual credentials to GitHub.

#### Vercel environment setup

To configure Resend for deployed environments:

1. Open your project in the [Vercel dashboard](https://vercel.com/dashboard).
2. Navigate to **Settings → Environment Variables**.
3. Add `RESEND_API_KEY` and enter your Resend API key.
4. Add `RESEND_FROM_EMAIL` and enter your verified sender address.
5. Select the environments that need email access:
   - **Preview** for preview deployments.
   - **Production** for production deployments.
   - **Development** if you use Vercel's development environment.
6. Save the variables.
7. Redeploy the relevant deployment so the new values are available.

Both variables must remain server-side. Never prefix them with
`NEXT_PUBLIC_`.

If an API key is exposed accidentally, revoke it in Resend and create a
replacement.

#### Configuration reference

| Variable | Purpose |
| --- | --- |
| `RESEND_ALLOW_TEST_SENDER` | Preview-only Resend test-sender opt-in; false by default |
| `RESEND_API_KEY` | Resend API key with permission to send email |
| `RESEND_FROM_EMAIL` | Sender email address on a domain verified in Resend |

The Resend transport requires both Resend variables. It trims surrounding
whitespace from the API key and rejects missing or invalid configuration
before making a request.

Do not use `onboarding@resend.dev` as a production sender. The Resend
transport rejects the test domain outside its explicitly permitted Preview
configuration. Actual delivery requires a verified sending domain and a
valid sender address accepted by Resend.

#### Helper behavior and limitations

The helper accepts one recipient and plain-text content. It validates email
addresses and rejects header injection, applies a ten-second request timeout,
and throws sanitized `MailError` errors with a category and optional HTTP
status.

It does not log credentials, message content, or provider responses. It does
not automatically retry requests, avoiding accidental duplicate messages.

#### Account-security email workflows

Social uses two separate email systems for account security:

- **Supabase Auth emails** are generated by Supabase Auth. These include
  password-recovery messages and email-change verification messages. They are
  delivered through the SMTP provider configured for the Supabase
  environment. In local development, the Supabase local stack routes Auth
  email through its local email-testing service.
- **Application email** is sent by Social's server-only Resend helper. After
  a successful password update, Social attempts a best-effort security
  notification to the authenticated account's email address. A Resend delivery
  failure does not undo the password update.

Email changes use Supabase Auth's double-confirmation workflow. The current
and new email addresses must be confirmed before the account email changes.
The email-change verification messages are Supabase Auth messages, not
Resend application notifications.

Password-reset requests do not count as password changes by themselves. A
successful password reset does count when Supabase Auth updates the password,
and it is subject to the same database-enforced password-change limits as a
password update initiated from the authenticated account flow.

#### Server-enforced account-change limits

The database enforces rolling limits on completed account changes:

| Operation | Rolling 24 hours | Rolling 14 days | Rolling 31 days |
| --- | ---: | ---: | ---: |
| Email changes | 2 | 4 | 5 |
| Password changes | 4 | 8 | 10 |

Only successful changes are recorded. Email changes are counted when the
verified email address is actually changed; password changes are counted when
the stored password hash changes. The database trigger enforces the limits
within the Auth update transaction and serializes concurrent changes for the
same user. The audit records are stored in a restricted security schema and
are not directly accessible to ordinary application roles.

#### Verification notes

The account-security email workflows have been manually checked in local
development: password-recovery email delivery, the Resend password-change
notification, and Supabase Auth email-change verification. Automated mailer
tests mock Resend requests; they do not send real emails.

Contributions, ideas, bug reports, and suggestions are welcome as the project develops.

Please use GitHub Issues and Pull Requests to discuss proposed changes and improvements.

All contributions should prioritize security, privacy, maintainability, accessibility, and user experience.

---

## License

No open-source license has been selected yet.

Until a license is added, all rights are reserved by the copyright holder. No permission to reuse, distribute, or modify this project is granted by default.
