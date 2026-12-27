import { listAgentIds, resolveDefaultAgentId } from "openclaw/plugin-sdk/agent-scope-runtime";
import { getGatewayRequestAuthorityV1 } from "openclaw/plugin-sdk/gateway-request-authority";
import { readRecentUserAssistantTextForSession } from "openclaw/plugin-sdk/session-store-runtime";
import { dispatchGatewayMethod } from "openclaw/plugin-sdk/gateway-method-runtime";
import { registerRooms } from "./rooms.mjs";
import { register } from "./runtime.mjs";

export default {
  id: "bighelp",
  name: "Bighelp",
  register(api) {
    registerRooms(api, {
      authority: getGatewayRequestAuthorityV1, dispatch: dispatchGatewayMethod,
    });
    register(api, {
      listAgentIds, resolveDefaultAgentId,
      authority: getGatewayRequestAuthorityV1,
      history: readRecentUserAssistantTextForSession,
    });
  },
};
