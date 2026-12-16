from shrub.v3.evg_build_variant import BuildVariant
from shrub.v3.evg_command import KeyValueParam, expansions_update
from shrub.v3.evg_task import EvgTask, EvgTaskDependency

from config_generator.components.funcs.bootstrap_mongo_orchestration import BootstrapMongoOrchestration
from config_generator.components.funcs.csfle_setup import CSFLESetup
from config_generator.components.funcs.csfle_teardown import CSFLETeardown
from config_generator.components.funcs.fetch_build import FetchBuild
from config_generator.components.funcs.fetch_det import FetchDET
from config_generator.components.funcs.run_tests import RunTests
from config_generator.components.funcs.upload_build import UploadBuild
from config_generator.etc.cse.compile import CompileCommon
from config_generator.etc.distros import compiler_to_vars, find_small_distro, make_distro_str
from config_generator.etc.function import merge_defns
from config_generator.etc.utils import TaskRef

SSL = 'openssl'
TAG = f'cse-rs-{SSL}'

# Substitute the experimental Rust rewrite of libmongocrypt for the C
# library when compiling. See .evergreen/scripts/compile-libmongocrypt-rs.sh.
RS_ENV = {'COMPILE_LIBMONGOCRYPT_RS': 'ON'}


class RsCyrusOpenSSLCompile(CompileCommon):
    ssl = 'OPENSSL'
    extra_env = RS_ENV

    name = 'cse-rs-sasl-cyrus-openssl-compile'


# Build the commands on the subclass so cls.ssl/cls.extra_env are visible.
RsCyrusOpenSSLCompile.commands = RsCyrusOpenSSLCompile.compile_commands(sasl='CYRUS')


def functions():
    return merge_defns(
        RsCyrusOpenSSLCompile.defn(),
    )


MATRIX = [
    ('rhel8-latest', 'gcc', None, 'cyrus'),
]

# Keep the matrix small: this variant exercises the Rust substitution, not
# the full CSE matrix. One replica set and one standalone server version.
TEST_MATRIX = [
    ('rhel8-latest', 'gcc', None, 'cyrus', ['auth'], ['server', 'replica'], ['latest']),
]

TOPOLOGY_TO_STR = {
    'server': 'server',
    'replica': 'replica_set',
}


def tasks():
    res = []

    for distro_name, compiler, arch, sasl in MATRIX:
        distro = find_small_distro(distro_name)
        compile_vars = compiler_to_vars(compiler)
        distro_str = make_distro_str(distro_name, compiler, arch)
        compile_task_name = f'cse-rs-sasl-{sasl}-{SSL}-{distro_str}-compile'

        commands = [
            RsCyrusOpenSSLCompile.call(vars=compile_vars if compile_vars else None),
            UploadBuild.call(),
        ]

        res.append(
            EvgTask(
                name=compile_task_name,
                run_on=distro.name,
                tags=[TAG, 'compile', distro_name, compiler, f'sasl-{sasl}', 'cse', SSL],
                commands=commands,
            )
        )

    for distro_name, compiler, arch, sasl, auths, topologies, server_vers in TEST_MATRIX:
        distro = find_small_distro(distro_name)
        distro_str = make_distro_str(distro_name, compiler, arch)
        compile_task_name = f'cse-rs-sasl-{sasl}-{SSL}-{distro_str}-compile'
        compile_vars = [KeyValueParam(key=key, value=value) for key, value in compiler_to_vars(compiler).items()]

        for auth, topology, server_ver in [(a, t, v) for a in auths for t in topologies for v in server_vers]:
            test_task_name = f'cse-rs-sasl-{sasl}-{SSL}-{distro_str}-test-{server_ver}-{topology}-{auth}'

            updates = compile_vars + [
                KeyValueParam(key='AUTH', value=auth),
                KeyValueParam(key='MONGODB_VERSION', value=server_ver),
                KeyValueParam(key='TOPOLOGY', value=TOPOLOGY_TO_STR[topology]),
                KeyValueParam(key='SSL', value=SSL),
            ]

            res.append(
                EvgTask(
                    name=test_task_name,
                    run_on=distro.name,
                    tags=[TAG, 'test', distro_name, compiler, f'sasl-{sasl}', 'cse', auth, topology, server_ver, SSL],
                    depends_on=[EvgTaskDependency(name=compile_task_name)],
                    commands=[
                        FetchBuild.call(build_name=compile_task_name),
                        expansions_update(updates=updates),
                        FetchDET.call(),
                        BootstrapMongoOrchestration.call(),
                        CSFLESetup.call(),
                        RunTests.call(),
                        CSFLETeardown.call(),
                    ],
                )
            )

    return res


def variants():
    expansions = {
        'CLIENT_SIDE_ENCRYPTION': 'on',
    }

    tasks_refs = [task.get_task_ref() for task in tasks()]
    tasks_refs.sort(key=lambda t: t.name)

    return [
        BuildVariant(
            name=TAG,
            display_name=f'{TAG} (libmongocrypt-rs substitution)',
            tasks=tasks_refs,
            expansions=expansions,
        ),
    ]
