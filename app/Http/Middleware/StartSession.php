<?php

declare(strict_types=1);

namespace App\Http\Middleware;

use Illuminate\Http\Request;
use Illuminate\Contracts\Session\Session;
use Illuminate\Session\Middleware\StartSession as FrameworkStartSession;

/** A visitor chooses how long an address is, so none is noted for one until the sign-in. */
final class StartSession extends FrameworkStartSession
{
    /** Longer than any address this app makes itself. */
    private const LONGEST_ADDRESS = 500;

    private const AFTER_SIGN_IN = 'url.intended';

    /** @param Session $session */
    protected function storeCurrentUrl(Request $request, $session): void
    {
        if ($request->user() !== null) {
            parent::storeCurrentUrl($request, $session);

            return;
        }

        $wanted = $session->get(self::AFTER_SIGN_IN);

        if (is_string($wanted) && strlen($wanted) > self::LONGEST_ADDRESS) {
            $session->forget(self::AFTER_SIGN_IN);
        }
    }
}
