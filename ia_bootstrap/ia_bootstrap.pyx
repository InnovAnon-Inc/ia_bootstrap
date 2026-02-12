#! /usr/bin/env python
# cython: language_level=3
# distutils: language=c++

# TODO need to manage a matrix:
# - is/want venv
# - is/want root
# - is/want chroot
# - is/want docker

import ast
from contextlib  import ExitStack, contextmanager
from dataclasses import dataclass
import dis
import hashlib
import importlib
import inspect
from io          import StringIO
import logging
import multiprocessing
import os
from pathlib     import Path
import platform
import re
import shlex
import shutil
import socket
import subprocess
from subprocess  import Popen
import sys
import sysconfig
import time
import tomllib
from types       import *
from typing      import *

##
#
##

# TODO move this probably

def setup_logging(name: str, level: int = logging.INFO) -> None:
    assert not logging.getLogger().hasHandlers()
    logging.basicConfig(
        level=level,
        format=f'%(asctime)s [%(levelname)s] [{name.upper()}] %(message)s',
        handlers=[logging.StreamHandler(sys.stdout)]
    )
    logging.info(f'logging configured at level {logging.getLevelName(level)}')
    assert logging.getLogger().hasHandlers()

def setup_logging_if_necessary(name: str, level:int=logging.INFO) -> None:
    if logging.getLogger().hasHandlers():
        logging.info('logging already configured')
        return
    assert not logging.getLogger().hasHandlers()
    setup_logging(name=name, level=level)

def clear_logging_handlers()->None:
    logging.info('clearing logging handlers')
    assert logging.getLogger().hasHandlers()
    root = logging.getLogger()
    for handler in root.handlers[:]:
        root.removeHandler(handler)
    assert not logging.getLogger().hasHandlers()

def clear_and_setup_logging(name:str, level:int=logging.INFO)->None:
    logging.info('re-initializing logging')
    clear_logging_handlers()
    setup_logging(name=name, level=level)

##
#
##

def _bootstrapped_inject_module(import_name:str, injected_modules:Dict[str,ModuleType])->None:
    module  :ModuleType            = importlib.import_module(import_name)
    injected_modules[import_name]  = module

def _bootstrapped_inject_modules(dependencies:Dict[str,str])->Dict[str,ModuleType]:
    injected_modules:Dict[str, ModuleType] = {}
    for import_name, package_name in dependencies.items():
        try:
            _bootstrapped_inject_module(import_name, injected_modules)
        except ImportError:
            logging.info(f"📦 Dependency '{package_name}' missing. Installing...")
            subprocess.check_call([sys.executable, "-m", "pip", "install", package_name])
            _bootstrapped_inject_module(import_name, injected_modules)
    logging.info(f"🚀 Environment provisioned: {list(injected_modules.keys())}")
    return injected_modules

def _bootstrapped_inject_globals(injected_modules:Dict[str,ModuleType], g)->List[str]: # TODO typehint
    added_keys      :List[str]             = []
    for name, mod in injected_modules.items():
        if name in g:
            continue
        g[name]                        = mod
        added_keys.append(name)
        logging.debug(f"💉 Injected {name} into global scope")
    return added_keys

def _bootstrapped_uninject_globals(added_keys:List[str], g)->None: # TODO typehint
        logging.info("🧹 Cleaning up injected globals...")
        for key in added_keys:
            if key in g:
                del g[key]

@contextmanager
def bootstrapped(dependencies: Dict[str, str]) -> Generator[Dict[str, ModuleType], None, None]:
    if is_bundled(): # NOTE testing
        try: yield {}
        finally: pass
        return

    injected_modules:Dict[str, ModuleType] = _bootstrapped_inject_modules(dependencies)
    g                                      = globals() # TODO typehint
    added_keys      :List[str]             = _bootstrapped_inject_globals(injected_modules, g)
    try:
        yield injected_modules
    finally:
        _bootstrapped_uninject_globals(added_keys, g)

##
#
##

def system_install(packages: List[str]) -> None:
    """The low-level worker. Just executes the install."""
    managers = { # TODO typehints
        'xbps-install': ['xbps-install', '-Sy'],
        'apt':          ['apt', 'install', '-y'],
        'dnf':          ['dnf', 'install', '-y'],
    }

    # Find the manager name (key) and the command (value)
    manager = next(((k, v) for k, v in managers.items() if shutil.which(k)), None) # TODO typehint
    
    if not manager:
        raise RuntimeError("No supported package manager found.")

    manager_name, cmd_prefix = manager # TODO typehint
    logging.info(f"🛠️ Installing via {manager_name}: {packages}")
    subprocess.check_call(cmd_prefix + packages)

def ensure_system_dependencies(requirements: Dict[str, Dict[str, str]]) -> None:
    """
    requirements = {
        'binary_name': {
            'apt': 'package-name',
            'xbps-install': 'package-name'
        }
    }
    """
    assert is_root(), "System dependency check requires root"
    
    # Detect manager once
    manager_bin = next((m for m in ['xbps-install', 'apt', 'dnf'] if shutil.which(m)), None) # TODO managers.keys() # TODO typehint
    if not manager_bin:
        raise RuntimeError("Could not identify system package manager.")

    # TODO helper functioons
    to_install: List[str] = []
    for bin_name, mapping in requirements.items():
        if not shutil.which(bin_name):
            pkg_name = mapping.get(manager_bin)
            if pkg_name:
                to_install.append(pkg_name)
            else:
                logging.error(f"No mapping found for {bin_name} using {manager_bin}")
    
    if to_install:
        system_install(to_install)

##
#
##

def bootstrap_environment()->None:
    # TODO need a quick way, at each stage, to check whether pip needs to be updated, and then to update it if necessary
    name    :str = get_simple_name()
    setup_logging_if_necessary(name)
    if not is_bundled():
        with bootstrapped(dependencies={ 'venv'            : 'venv', }):            # host requires venv
            #import venv
            ensure_venv_if_not_docker()
        assert is_venv()
    with bootstrapped(dependencies={ 'lib_programname' : 'lib_programname', }): # in host venv
        #import lib_programname
        name     = get_sophisticated_name()
    with bootstrapped(dependencies={ 'setproctitle'    : 'setproctitle', }):
        import setproctitle
        setproctitle.setproctitle(name)
    with bootstrapped(dependencies={ 'dotenv'          : 'dotenv', }):
        import dotenv
        dotenv.load_dotenv()

    #logging.error(f'environ: {os.environ["GH_TOKEN"]}')

    # TODO docopt
    clear_and_setup_logging(name)

    elevate_if_necessary() # NOTE we'll make this optional
    assert is_root()
    # TODO update package manager if necessary

    # TODO enter chroot if necessary and also desired

    # TODO dockerize
    #with bootstrapped(dependencies={'dockerfile_parse': 'dockerfile_parse'}):
    #with bootstrapped(dependencies={ 'python_on_whales': 'python-on-whales', }): # also dockerfile_parse
    #dockerize_if_necessary() # NOTE we'll make this optional
    #assert is_docker()

# TODO config dataclass ==> autogen __doc__ ==> docopt
def main()->None:
    bootstrap_environment()

