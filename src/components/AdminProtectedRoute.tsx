import { useEffect, useState } from "react";
import { Navigate } from "react-router-dom";
import { Heart } from "lucide-react";
import { supabase } from "@/integrations/supabase/client";

type AuthState = "loading" | "authed" | "unauthed";

export const AdminProtectedRoute = ({ children }: { children: React.ReactNode }) => {
  const [state, setState] = useState<AuthState>("loading");

  useEffect(() => {
    let mounted = true;

    const checkAdmin = async (hasSession?: boolean) => {
      if (hasSession === false) {
        if (mounted) setState("unauthed");
        return;
      }

      const { data: sessionData, error: sessionError } = await supabase.auth.getSession();
      if (!mounted) return;
      if (sessionError || !sessionData.session) {
        setState("unauthed");
        return;
      }

      const { data: isAdmin, error } = await supabase.rpc("is_current_user_admin");
      if (!mounted) return;
      setState(!error && isAdmin ? "authed" : "unauthed");
    };

    void checkAdmin();

    const { data: { subscription } } = supabase.auth.onAuthStateChange((_event, session) => {
      if (!mounted) return;
      setState(session ? "loading" : "unauthed");
      // Avoid issuing another auth request while the auth-state callback holds its lock.
      queueMicrotask(() => { if (mounted) void checkAdmin(!!session); });
    });

    return () => { mounted = false; subscription.unsubscribe(); };
  }, []);

  if (state === "loading") {
    return (
      <div className="min-h-dvh warm-gradient flex items-center justify-center">
        <Heart className="h-8 w-8 text-primary animate-pulse" />
      </div>
    );
  }

  if (state === "unauthed") return <Navigate to="/admin" replace />;

  return <>{children}</>;
};
