import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { useEffect } from "react";
import { ArrowRight, ChartNoAxesCombined, ShieldCheck, WalletCards, Zap } from "lucide-react";

import { Button } from "@/components/ui/button";
import { supabase } from "@/integrations/supabase/client";
import { LandingAssistant } from "@/components/landing-assistant";
import { SupportContact } from "@/components/support-contact";

export const Route = createFileRoute("/")({
  head: () => ({
    meta: [
      { title: "Fin3a AI — Personal Financial Intelligence" },
      {
        name: "description",
        content: "Bring your everyday money into focus with AI-powered spending insights, cash-flow clarity and a connected fiat and crypto wallet.",
      },
      { property: "og:title", content: "Fin3a AI — Personal Financial Intelligence" },
      {
        property: "og:description",
        content: "Bring your everyday money into focus with AI-powered spending insights, cash-flow clarity and a connected fiat and crypto wallet.",
      },
      { property: "og:type", content: "website" },
      { name: "twitter:card", content: "summary_large_image" },
    ],
  }),
  component: Landing,
});

function Landing() {
  const navigate = useNavigate();

  // OAuth (Google / Lovable) returns to this origin — send signed-in users in.
  useEffect(() => {
    supabase.auth.getUser().then(({ data }) => {
      if (data.user) navigate({ to: "/dashboard", replace: true });
    });
  }, [navigate]);

  const features = [
    {
      icon: ChartNoAxesCombined,
      title: "Understand your money",
      description: "See income, spending and upcoming bills together, so your next decision starts with a clearer picture.",
    },
    {
      icon: ShieldCheck,
      title: "Make informed decisions",
      description: "Ask Fin3a AI questions and turn your financial activity into practical, evidence-led guidance.",
    },
    {
      icon: WalletCards,
      title: "One connected wallet",
      description: "Manage your NGN and USD balances alongside supported crypto addresses, with deposits converted to your selected wallet currency.",
    },
  ];

  return (
    <div className="min-h-screen">
      <header className="mx-auto flex h-16 max-w-6xl items-center justify-between px-4 sm:px-6">
        <span className="font-display text-lg font-semibold tracking-tight" aria-label="Fin3a">
          Fin<span className="text-primary">3a</span>
        </span>
        <Link to="/auth" search={{ method: "email", mode: "signin" }} className="text-sm font-medium text-muted-foreground transition hover:text-foreground">
          Sign in
        </Link>
      </header>

      <main>
        <section className="mx-auto max-w-6xl px-4 pb-10 pt-10 sm:px-6 sm:pb-14 sm:pt-16">
          <div className="max-w-3xl">
            <p className="mb-4 text-xs font-semibold uppercase tracking-[0.2em] text-primary">
              AI-first personal finance
            </p>
            <h1 className="max-w-3xl font-display text-4xl font-semibold leading-tight tracking-tight sm:text-5xl">
              See your money clearly. <span className="text-primary">Move forward confidently.</span>
            </h1>
            <p className="mt-5 max-w-2xl text-base leading-relaxed text-muted-foreground sm:text-lg">
              Fin3a brings your everyday finances into focus — helping you understand what you earn,
              where it goes, what is coming due, and how long your money may last.
            </p>
            <div className="mt-7 flex flex-wrap items-center gap-3">
              <Button asChild size="lg">
                <a href="#try-fin3a-ai">
                  Explore Fin3a AI <ArrowRight className="ml-2 size-4" />
                </a>
              </Button>
              <Button asChild size="lg" variant="outline">
                <Link to="/auth" search={{ method: "email", mode: "signup" }}>Create your free account</Link>
              </Button>
            </div>
            <p className="mt-4 text-xs text-muted-foreground">
              Start with a question. Sign in to explore insights based on your own financial records.
            </p>
          </div>
        </section>

        <section aria-label="What you can do with Fin3a" className="mx-auto max-w-6xl px-4 pb-12 sm:px-6 sm:pb-16">
          <div className="grid gap-3 md:grid-cols-3">
            {features.map(({ icon: Icon, title, description }) => (
              <article key={title} className="rounded-2xl border border-border bg-card p-5 shadow-sm transition-colors hover:border-primary/40">
                <span className="mb-4 flex size-10 items-center justify-center rounded-xl bg-primary/10 text-primary">
                  <Icon className="size-5" />
                </span>
                <h2 className="font-display text-base font-semibold">{title}</h2>
                <p className="mt-2 text-sm leading-relaxed text-muted-foreground">{description}</p>
              </article>
            ))}
          </div>
        </section>

        <LandingAssistant />
      </main>

      <div className="mx-auto max-w-6xl px-4 pb-8 sm:px-6">
        <p className="flex items-center gap-2 text-sm font-medium text-topfloor-gold">
          <Zap className="size-4 fill-topfloor-gold" />
          Powered by Top Floor
        </p>
      </div>

      <footer className="border-t border-border/60 py-8 text-center text-sm text-muted-foreground">
        <div className="flex flex-col items-center gap-2">
          <span>© 2026 Fin3a. All rights reserved.</span>
          <SupportContact className="text-sm text-muted-foreground underline-offset-4 hover:text-foreground hover:underline" />
        </div>
      </footer>
    </div>
  );
}
