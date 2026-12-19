"""Dev-only: verify Pi's generated configuration/reference files without overwriting either tree."""
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from contract import PI_SHA, isolated, sha256

# Force the checked-out schema definitions even when the installed pi-ai version is different.
RENDER = r"""
import { registerHooks } from 'node:module';
import { pathToFileURL } from 'node:url';
const packages = pathToFileURL(process.cwd() + '/packages/');
registerHooks({resolve(id, ctx, next) {
    const match = /^@earendil-works\/pi-ai\/providers\/(model-schema|compat-schema)$/.exec(id);
    return next(match ? new URL('ai/src/providers/' + match[1] + '.ts', packages).href : id, ctx);
}});
const { renderConfigSchemas } = await import('./packages/coding-agent/scripts/generate-schemas.ts');
const { renderReferences } = await import('./packages/coding-agent/scripts/generate-references.ts');
console.log(JSON.stringify(Object.fromEntries([...renderConfigSchemas(), ...renderReferences()])));
"""


def expand(schema):
    definitions = schema.get('$defs', {})
    used = set()
    def visit(node, stack=()):
        if isinstance(node,list):
            return [visit(x,stack) for x in node]
        if not isinstance(node,dict):
            return node
        out = {}
        if '$ref' in node:
            ref = node['$ref']
            name = ref.removeprefix('#/$defs/')
            if ref == name or name not in definitions:
                raise ValueError(f'missing local definition: {ref}')
            if name in stack:
                raise ValueError(f'cyclic local definition: {ref}')
            used.add(name)
            out = visit(definitions[name], (*stack,name))
        for key, value in node.items():
            if key not in ('$ref','$defs'):
                # Annotations are data at the use site, not schemas inside the definition.
                out[key] = value if key in ('description','default','deprecated','examples','readOnly','title','writeOnly') else visit(value,stack)
        return out
    resolved = visit(schema)
    unused = definitions.keys() - used
    if unused:
        raise ValueError(f'unused definitions: {sorted(unused)}')
    return resolved


def check():
    local = {'$defs': {'Mode': {'type':'string'}}, 'properties': {
        'left': {'$ref':'#/$defs/Mode','default':'a','description':'first','deprecated':True},
        'right': {'$ref':'#/$defs/Mode','default':'b','description':'second'}}}
    resolved=expand(local)
    for k,v in local['properties'].items():
        assert resolved['properties'][k] == dict(type='string', **{key:x for key,x in v.items() if key!='$ref'})
    for bad,why in [({'$defs':local['$defs']},'unused'), ({'$ref':'#/$defs/X'},'missing')]:
        try: expand(bad)
        except ValueError as error: assert why in str(error)
        else: raise AssertionError(why)


def main():
    check()
    checkout = Path(sys.argv[1]).resolve()
    git = ['git','-C',checkout]
    assert subprocess.check_output([*git,'rev-parse','HEAD'],text=True).strip()==PI_SHA
    assert not subprocess.check_output([*git,'status','--porcelain','--untracked-files=no'])
    with tempfile.TemporaryDirectory() as d:
        def render():
            return subprocess.check_output([shutil.which('node'),'--input-type=module','-e',RENDER],cwd=checkout,
                                          env=isolated(Path(d)),timeout=25)
        raw=render()
        assert raw==render(), 'non-deterministic schema or reference generation'
    files=json.loads(raw)
    kinds=('models','settings','keybindings','theme','mcp')
    assert set(files)=={f'schemas/{k}.schema.json' for k in kinds}|{'docs/models-configuration.md'}
    for filename,text in files.items():
        assert (checkout/'packages/coding-agent'/filename).read_bytes()==text.encode(), filename
        if filename.endswith('.json'):
            schema=json.loads(text)
            assert schema['$id']=='https://pi.dev/'+filename
            expand(schema)
        print(filename,sha256(text.encode()))


if __name__=='__main__':
    main()
