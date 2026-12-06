# Contract deployment and source publication

1. Deploy using the approved inputs. Keep the completed Forge broadcast file with
   the deployment record. Use the build artifacts in `out/` and the local compiler
   from the deployment build with the repository's default compilation profile.
2. From the repository root, export `RPC_URL` for the deployment chain and pass
   the broadcast file to the publisher. Replace `<Script>` and `<chainId>` with
   the deployed script name and chain ID.

   ```sh
   npm run verify:sourcify -- 'broadcast/<Script>.s.sol/<chainId>/run-latest.json'
   ```

   The publisher checks the script deployments, CREATE and CREATE2 children
   recorded by Forge, and current implementations in ERC-1967 slots. You can also
   pass a JSON file containing a list of `{"name":"…","address":"0x…"}` entries,
   on its own or alongside the broadcast file. Use the same chain for every input.
3. Confirm that every row is published and keep the final table with the deployment
   record. If you verified in-line with `forge script … --broadcast --verify --verifier sourcify`,
   still run the publisher to cover the full deployment. Add `--check` before the
   input paths for a read-only report. An incomplete report exits non-zero.

## Instances from external factories

For an instance compiled in another codebase, reuse the factory's published
compilation input. Fetch the factory's
`GET /server/v2/contract/{chainId}/{factoryAddress}?fields=stdJsonInput,compilation.compilerVersion`
record from `https://sourcify.dev`. Submit to the **instance** address using
`POST /server/v2/verify/{chainId}/{instanceAddress}` and
`Content-Type: application/json`. The JSON body uses this shape. Supply the full
input object and compiler version from the factory record, and use the instance
contract's source path and name from that compilation.

```json
{
  "stdJsonInput": {},
  "compilerVersion": "0.8.30+commit.73712a01",
  "contractIdentifier": "contracts/Instance.sol:Instance"
}
```

Poll `GET /server/v2/verify/{verificationId}` with the ID returned by the submission.
Then rerun the publisher with `--check` and keep the updated table.
See the [Sourcify v2 API documentation](https://docs.sourcify.dev/docs/api/).
